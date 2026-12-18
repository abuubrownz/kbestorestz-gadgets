-- KBestoreTZ RBAC security regression suite.
--
-- WARNING: RUN ONLY ON A THROWAWAY STAGING CLONE.
-- This suite creates auth users, changes assignments and audits, then ROLLBACKs
-- the entire transaction. Never point this at production.
--
-- Requires the full corrective migration chain:
--   20261028120000 -> 20261109120000 -> 20261109121000 ->
--   20261109121500 -> 20261109122000 -> 20261128120000 ->
--   20261128121000 -> 20261128122000 -> 20261128123000
--
-- Run with the project-owner / migration role (not the browser anon key).

begin;

create schema if not exists rbac_test;

create or replace function rbac_test.assert(p_ok boolean, p_message text)
returns void language plpgsql as $$
begin
  if p_ok is not true then
    raise exception 'ASSERTION FAILED: %', p_message;
  end if;
end;
$$;

create or replace function rbac_test.expect_error(p_sql text, p_message text)
returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if sqlerrm like 'ASSERTION FAILED:%' then
      raise;
    end if;
    return;
  end;
  raise exception 'ASSERTION FAILED: expected error but statement succeeded: %', p_message;
end;
$$;

create or replace function rbac_test.new_user(p_label text)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id uuid := gen_random_uuid();
begin
  insert into auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at
  ) values (
    v_id, 'authenticated', 'authenticated',
    'rbac-' || lower(p_label) || '-' || substr(v_id::text, 1, 8) || '@example.test',
    '', now(), '{}'::jsonb, '{}'::jsonb, now(), now()
  );
  return v_id;
end;
$$;

create or replace function rbac_test.as_user(p_user uuid, p_aal text default 'aal2')
returns void language sql as $$
  select set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', p_user::text, 'role', 'authenticated', 'aal', p_aal)::text,
    true
  );
$$;

create or replace function rbac_test.no_user()
returns void language sql as $$
  select set_config('request.jwt.claims', '', true);
$$;

create or replace function rbac_test.role_id(p_code text)
returns uuid language sql stable as $$
  select id from public.roles where code = p_code;
$$;

create or replace function rbac_test.grant_role(
  p_user uuid, p_role text, p_branch uuid default null, p_reason text default 'test setup'
)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id uuid;
begin
  perform set_config('app.rbac_bootstrap', 'on', true);
  insert into public.user_role_assignments (user_id, role_id, branch_id, reason)
  values (p_user, rbac_test.role_id(p_role), p_branch, p_reason)
  returning id into v_id;
  perform set_config('app.rbac_bootstrap', 'off', true);
  return v_id;
end;
$$;

-- Shared fixture ----------------------------------------------------------------
do $$
declare
  v_branch uuid;
  v_other_branch uuid;
begin
  insert into public.branches (code, name)
  values ('rbac-test-branch', 'RBAC Test Branch')
  on conflict (code) do update set name = excluded.name
  returning id into v_branch;

  insert into public.branches (code, name)
  values ('rbac-test-other', 'RBAC Test Other Branch')
  on conflict (code) do update set name = excluded.name
  returning id into v_other_branch;

  perform set_config('rbac_test.branch', v_branch::text, true);
  perform set_config('rbac_test.other_branch', v_other_branch::text, true);
end;
$$;

-- RBAC-01: customer self-scope cannot satisfy a branch predicate ---------------
do $$
declare
  v_customer uuid := rbac_test.new_user('customer');
begin
  perform rbac_test.as_user(v_customer);
  perform rbac_test.assert(
    (select scope = 'self' from public.roles where code = 'customer'),
    'RBAC-01: customer role must be self-scope'
  );
  perform rbac_test.assert(
    not app.has_permission('account.read_own', current_setting('rbac_test.branch')::uuid),
    'RBAC-01: self-scope customer grant must not pass a branch check'
  );
  perform rbac_test.assert(
    app.has_permission('account.read_own', null),
    'RBAC-01: self-scope customer own-data permission must work'
  );
  perform rbac_test.no_user();
end;
$$;

-- RBAC-02: approval must be independent, unexpired and single-use --------------
do $$
declare
  v_requester uuid := rbac_test.new_user('requester');
  v_target uuid := rbac_test.new_user('target');
  v_request uuid;
begin
  insert into public.role_assignment_requests (
    target_user_id, role_id, requested_by, reason, status
  ) values (
    v_target, rbac_test.role_id('admin'), v_requester, 'independent approval test', 'pending'
  ) returning id into v_request;

  perform rbac_test.expect_error(
    format(
      $sql$update public.role_assignment_requests
           set status = 'approved', decided_by = %L, decided_at = now()
           where id = %L$sql$, v_requester::text, v_request
    ),
    'RBAC-02: self-approval must fail'
  );

  perform rbac_test.assert(
    exists (
      select 1 from public.role_assignment_requests
      where id = v_request and expires_at is not null
    ),
    'RBAC-02: approvals must expire'
  );

  perform set_config('app.rbac_bootstrap', 'on', true);
  update public.role_assignment_requests
  set status = 'expired', expires_at = now() - interval '1 second'
  where id = v_request;
  perform set_config('app.rbac_bootstrap', 'off', true);
end;
$$;

-- RBAC-03: legacy staff rows are branch-scoped, never silent globals -----------
do $$
begin
  perform rbac_test.assert(
    to_regclass('public.user_roles_legacy') is not null,
    'RBAC-03: legacy snapshot must exist before cutover'
  );
  perform rbac_test.assert(
    not exists (
      select 1
      from public.user_role_assignments ura
      join public.roles r on r.id = ura.role_id
      where ura.branch_id is null
        and r.code in ('admin', 'technician', 'store_manager', 'finance_officer')
        and ura.reason = 'Migrated from legacy user_roles'
        and ura.revoked_at is null
    ),
    'RBAC-03: no migrated staff row may remain global'
  );
end;
$$;

-- RBAC-04: no null-auth or service-role direct write path -----------------------
do $$
begin
  perform rbac_test.no_user();
  perform set_config('app.rbac_bootstrap', 'off', true);
  perform rbac_test.expect_error(
    format(
      'insert into public.user_role_assignments (user_id, role_id, reason) values (%L, %L, %L)',
      gen_random_uuid()::text, rbac_test.role_id('customer')::text, 'bad null-actor write'
    ),
    'RBAC-04: null-auth assignment write must fail'
  );
  perform rbac_test.assert(
    not has_table_privilege('service_role', 'public.user_role_assignments', 'INSERT'),
    'RBAC-04: service_role must not have INSERT on assignments'
  );
  perform rbac_test.assert(
    not has_table_privilege('service_role', 'public.role_assignment_requests', 'UPDATE'),
    'RBAC-04: service_role must not have UPDATE on approval requests'
  );
end;
$$;

-- RBAC-05: Super Admin is global only -------------------------------------------
do $$
declare
  v_user uuid := rbac_test.new_user('branch-sa');
begin
  perform rbac_test.expect_error(
    format(
      'insert into public.user_role_assignments (user_id, role_id, branch_id, reason) values (%L, %L, %L, %L)',
      v_user::text, rbac_test.role_id('super_admin')::text,
      current_setting('rbac_test.branch')::uuid::text, 'bad branch SA'
    ),
    'RBAC-05: branch-scoped Super Admin must be rejected'
  );
  perform rbac_test.assert(
    (select scope = 'global' from public.roles where code = 'super_admin'),
    'RBAC-05: super_admin role must be global-scope'
  );
end;
$$;

-- RBAC-06: audit coverage and append-only protection ---------------------------
do $$
begin
  perform rbac_test.assert(
    (select count(*) from information_schema.columns
     where table_schema = 'public' and table_name = 'audit_logs'
       and column_name in ('actor_type','actor_aal','ip_address','user_agent','request_id')) >= 5,
    'RBAC-06: all audit context columns must exist'
  );
  perform rbac_test.expect_error(
    'truncate table public.audit_logs',
    'RBAC-06: audit truncate must be blocked'
  );
  perform rbac_test.assert(
    exists (
      select 1 from pg_trigger
      where tgrelid = 'public.role_assignment_requests'::regclass
        and tgname = 'audit_assignment_requests' and not tgisinternal
    ),
    'RBAC-06: approval requests must be audited'
  );
end;
$$;

-- RBAC-07: last global Super Admin cannot be revoked or deleted ----------------
do $$
declare
  v_sa1 uuid := rbac_test.new_user('sa-one');
  v_sa2 uuid := rbac_test.new_user('sa-two');
  v_sa2_assignment uuid;
  v_other record;
  v_original uuid[];
begin
  v_sa2_assignment := rbac_test.grant_role(v_sa2, 'super_admin', null, 'quorum test');

  select array_agg(distinct ura.user_id) into v_original
  from public.user_role_assignments ura
  join public.roles r on r.id = ura.role_id
  where r.code = 'super_admin' and r.scope = 'global'
    and ura.revoked_at is null and ura.user_id not in (v_sa1, v_sa2);

  perform rbac_test.grant_role(v_sa1, 'super_admin', null, 'quorum test');
  perform set_config('app.rbac_bootstrap', 'on', true);

  for v_other in
    select ura.id
    from public.user_role_assignments ura
    join public.roles r on r.id = ura.role_id
    where r.code = 'super_admin' and r.scope = 'global'
      and ura.revoked_at is null and ura.user_id not in (v_sa1, v_sa2)
  loop
    update public.user_role_assignments
    set revoked_at = now(), reason = 'temporarily revoked by regression suite'
    where id = v_other.id;
  end loop;
  perform set_config('app.rbac_bootstrap', 'off', true);

  perform rbac_test.as_user(v_sa1);
  perform rbac_test.expect_error(
    format('select app.revoke_role(%L)', v_sa2_assignment::text),
    'RBAC-07: second-to-last Super Admin cannot be revoked'
  );
  perform rbac_test.expect_error(
    format('delete from public.user_role_assignments where id = %L', v_sa2_assignment::text),
    'RBAC-07: last Super Admin assignment cannot be deleted'
  );
  perform rbac_test.no_user();

  -- Restore the temporary clone state.
  perform set_config('app.rbac_bootstrap', 'on', true);
  if v_original is not null then
    for v_other in select unnest(v_original) as user_id loop
      perform rbac_test.grant_role(v_other.user_id, 'super_admin', null, 'regression restore');
    end loop;
  end if;
  perform set_config('app.rbac_bootstrap', 'off', true);
end;
$$;

-- RBAC-08 / RBAC-16: approval limits are structured and fail closed ------------
do $$
declare
  v_finance uuid := rbac_test.new_user('finance');
  v_limit uuid;
begin
  perform rbac_test.grant_role(
    v_finance, 'finance_officer', current_setting('rbac_test.branch')::uuid
  );

  insert into public.approval_limits (
    role_id, permission_code, amount_minor, currency, branch_id
  ) values (
    rbac_test.role_id('finance_officer'), 'refunds.approve', 100000,
    'TZS', current_setting('rbac_test.branch')::uuid
  ) returning id into v_limit;

  perform rbac_test.as_user(v_finance);
  perform rbac_test.assert(
    app.check_approval_limit('refunds.approve', 50000, current_setting('rbac_test.branch')::uuid),
    'RBAC-08: in-limit refund must pass'
  );
  perform rbac_test.expect_error(
    format(
      'select app.assert_approval_limit(%L, %L, %L)',
      'refunds.approve', 200000::bigint, current_setting('rbac_test.branch')::uuid::text
    ),
    'RBAC-08: over-limit refund must fail'
  );
  perform rbac_test.assert(
    not app.check_approval_limit(
      'refunds.approve', 50000, current_setting('rbac_test.other_branch')::uuid
    ),
    'RBAC-16: branch-specific limit must not apply elsewhere'
  );
  perform rbac_test.no_user();
end;
$$;

-- RBAC-09: technician ticket scope helper --------------------------------------
do $$
declare
  v_tech uuid := rbac_test.new_user('tech');
  v_stranger uuid := rbac_test.new_user('stranger');
  v_branch uuid := current_setting('rbac_test.branch')::uuid;
begin
  perform rbac_test.grant_role(v_tech, 'technician', v_branch);
  perform rbac_test.as_user(v_tech);
  perform rbac_test.assert(
    app.can_access_repair_ticket(v_branch, v_tech),
    'RBAC-09: assigned technician must see the ticket'
  );
  perform rbac_test.assert(
    not app.can_access_repair_ticket(v_branch, v_stranger),
    'RBAC-09: unassigned technician must not see the ticket'
  );
  perform rbac_test.as_user(v_tech, 'aal1');
  perform rbac_test.assert(
    not app.can_access_repair_ticket(v_branch, v_tech),
    'RBAC-09: AAL1 technician must not see tickets'
  );
  perform rbac_test.no_user();
end;
$$;

-- RBAC-10: AAL1 is insufficient for staff branch access ------------------------
do $$
declare
  v_admin uuid := rbac_test.new_user('aal1-admin');
begin
  perform rbac_test.grant_role(
    v_admin, 'admin', current_setting('rbac_test.branch')::uuid
  );
  perform rbac_test.as_user(v_admin, 'aal1');
  perform rbac_test.assert(not app.is_aal2(), 'RBAC-10: AAL1 must be detected');
  perform rbac_test.assert(
    not app.can_access_branch('branches.read', current_setting('rbac_test.branch')::uuid),
    'RBAC-10: AAL1 branch access must be denied'
  );
  perform rbac_test.as_user(v_admin);
  perform rbac_test.assert(
    app.can_access_branch('branches.read', current_setting('rbac_test.branch')::uuid),
    'RBAC-10: AAL2 branch access must work'
  );
  perform rbac_test.no_user();
end;
$$;

-- RBAC-11: expiry/revocation cannot be reused ----------------------------------
do $$
declare
  v_user uuid := rbac_test.new_user('expiry');
  v_assignment uuid;
begin
  v_assignment := rbac_test.grant_role(
    v_user, 'technician', current_setting('rbac_test.branch')::uuid
  );
  perform rbac_test.expect_error(
    format(
      'update public.user_role_assignments set expires_at = now() + interval ''1 day'' where id = %L',
      v_assignment::text
    ),
    'RBAC-11: expiry extension must fail'
  );
  perform set_config('app.rbac_bootstrap', 'on', true);
  update public.user_role_assignments set revoked_at = now() where id = v_assignment;
  perform set_config('app.rbac_bootstrap', 'off', true);
  perform rbac_test.expect_error(
    format(
      'update public.user_role_assignments set revoked_at = null where id = %L',
      v_assignment::text
    ),
    'RBAC-11: revoked assignment reactivation must fail'
  );
end;
$$;

-- RBAC-12: masked customer directory -------------------------------------------
do $$
declare
  v_customer uuid := rbac_test.new_user('masked-customer');
  v_admin uuid := rbac_test.new_user('masked-admin');
  v_sa uuid := rbac_test.new_user('masked-sa');
begin
  update public.profiles set phone = '+255700000001' where id = v_customer;
  perform rbac_test.grant_role(v_admin, 'admin', current_setting('rbac_test.branch')::uuid);
  perform rbac_test.grant_role(v_sa, 'super_admin', null, 'mask test');

  perform rbac_test.as_user(v_admin);
  perform rbac_test.assert(
    (select phone is null from public.staff_customer_directory where id = v_customer),
    'RBAC-12: branch staff must see masked phone'
  );
  perform rbac_test.as_user(v_sa);
  perform rbac_test.assert(
    (select phone = '+255700000001' from public.staff_customer_directory where id = v_customer),
    'RBAC-12: global Super Admin may see phone'
  );
  perform rbac_test.no_user();
end;
$$;

-- RBAC-14: rollback source is preserved ----------------------------------------
do $$
begin
  perform rbac_test.assert(
    (select count(*) from information_schema.columns
     where table_schema = 'public' and table_name = 'user_roles_legacy'
       and column_name in ('user_id','role','branch_id','mapped','snapshotted_at')) = 5,
    'RBAC-14: all legacy snapshot columns must exist'
  );
end;
$$;

-- RBAC-15: FK deletion safety ---------------------------------------------------
do $$
declare
  v_role_id uuid := rbac_test.role_id('finance_officer');
begin
  -- The RBAC-08 block inserted a branch-scoped limit for this role and the
  -- whole suite rolls back, so the FK is present for this assertion.
  perform rbac_test.expect_error(
    format('delete from public.roles where id = %L', v_role_id::text),
    'RBAC-15: role referenced by approval limits must not be silently deleted'
  );
end;
$$;

-- RBAC-17: secure workflow RPC path ---------------------------------------------
do $$
declare
  v_target uuid := rbac_test.new_user('workflow-target');
  v_admin uuid := rbac_test.new_user('workflow-admin');
  v_sa uuid := rbac_test.new_user('workflow-sa');
  v_request uuid;
  v_assignment uuid;
begin
  perform rbac_test.grant_role(v_admin, 'admin', current_setting('rbac_test.branch')::uuid);
  perform rbac_test.grant_role(v_sa, 'super_admin', null, 'workflow test');

  perform rbac_test.as_user(v_target);
  v_request := app.request_role('technician', current_setting('rbac_test.branch')::uuid, 'workflow test request');
  perform rbac_test.as_user(v_sa);
  perform rbac_test.assert(
    app.decide_role_request(v_request, true, 'approved by test') = v_request,
    'RBAC-17: Super Admin decision RPC must work'
  );

  perform rbac_test.as_user(v_admin);
  v_assignment := app.assign_role(
    v_target, 'technician', current_setting('rbac_test.branch')::uuid, v_request
  );
  perform rbac_test.assert(v_assignment is not null, 'RBAC-17: assignment RPC must work');
  perform rbac_test.expect_error(
    format(
      'select app.assign_role(%L, %L, %L, %L)',
      v_target::text, 'technician', current_setting('rbac_test.branch')::uuid::text, v_request::text
    ),
    'RBAC-17: approval must be single-use'
  );
  perform rbac_test.no_user();
end;
$$;

-- RBAC-18 / RBAC-19: membership oracle removed, unsafe helper removed ----------
do $$
declare
  v_user uuid := rbac_test.new_user('membership');
begin
  perform rbac_test.assert(
    to_regprocedure('app.can_access_branch(uuid)') is null,
    'RBAC-19: untyped can_access_branch(uuid) must not exist'
  );
  perform rbac_test.assert(
    not has_function_privilege('authenticated', 'public.has_role(uuid, public.app_role)', 'EXECUTE'),
    'RBAC-18: authenticated role must not execute arbitrary has_role probes'
  );
  perform rbac_test.as_user(v_user);
  perform rbac_test.assert(
    app.has_own_role('customer'),
    'RBAC-18: own-role helper must work'
  );
  perform rbac_test.no_user();
end;
$$;

-- RBAC-13 placeholder: the supplied CTO extract did not include the finding
-- text. No remediation is claimed; docs/RBAC_FIX_MAPPING.md records it as
-- unresolved pending the original report excerpt.

rollback;
