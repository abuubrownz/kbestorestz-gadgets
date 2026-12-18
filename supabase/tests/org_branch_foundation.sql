-- KBestoreTZ organization / branch / employee-assignment regression suite.
--
-- WARNING: RUN ONLY ON A THROWAWAY STAGING CLONE.
-- The suite creates auth users, branches, staff records and audit rows, then
-- ROLLBACKs. It requires the full migration chain through
-- 20261202120000_org_branch_foundation.sql.
--
-- Run with the project-owner / migration role, not the browser anon key.

begin;

create schema if not exists org_test;

create or replace function org_test.assert(p_ok boolean, p_message text)
returns void language plpgsql as $$
begin
  if p_ok is not true then
    raise exception 'ASSERTION FAILED: %', p_message;
  end if;
end;
$$;

create or replace function org_test.expect_error(p_sql text, p_message text)
returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if sqlerrm like 'ASSERTION FAILED:%' then
      raise;
    end if;
    -- 42501 = insufficient privilege/RLS, P0001 = explicit raise_exception.
    if sqlstate in ('42501', 'P0001') then
      return;
    end if;
    raise;
  end;
  raise exception 'ASSERTION FAILED: expected error but statement succeeded: %', p_message;
end;
$$;

create or replace function org_test.new_user(p_label text)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id uuid := gen_random_uuid();
begin
  insert into auth.users (
    id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at
  ) values (
    v_id, 'authenticated', 'authenticated',
    'org-' || lower(p_label) || '-' || substr(v_id::text, 1, 8) || '@example.test',
    '', now(), '{}'::jsonb, '{}'::jsonb, now(), now()
  );
  return v_id;
end;
$$;

create or replace function org_test.as_user(p_user uuid, p_aal text default 'aal2')
returns void language sql as $$
  select set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', p_user::text, 'role', 'authenticated', 'aal', p_aal)::text,
    true
  );
$$;

create or replace function org_test.role_id(p_code text)
returns uuid language sql stable as $$
  select id from public.roles where code = p_code;
$$;

create or replace function org_test.grant_role(
  p_user uuid,
  p_role text,
  p_branch uuid default null,
  p_reason text default 'org test setup'
)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id uuid;
begin
  perform set_config('app.rbac_bootstrap', 'on', true);
  insert into public.user_role_assignments (user_id, role_id, branch_id, reason)
  values (p_user, org_test.role_id(p_role), p_branch, p_reason)
  returning id into v_id;
  perform set_config('app.rbac_bootstrap', 'off', true);
  return v_id;
end;
$$;

create or replace function org_test.staff_profile(
  p_user uuid,
  p_number text,
  p_title text
)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.staff_profiles (user_id, employee_number, job_title, employment_status)
  values (p_user, p_number, p_title, 'active');
end;
$$;

-- Fixture users ---------------------------------------------------------------
do $$
begin
  perform set_config('org_test.super', org_test.new_user('super')::text, true);
  perform set_config('org_test.manager_a', org_test.new_user('manager-a')::text, true);
  perform set_config('org_test.manager_b', org_test.new_user('manager-b')::text, true);
  perform set_config('org_test.employee', org_test.new_user('employee')::text, true);
  perform set_config('org_test.customer', org_test.new_user('customer')::text, true);
end;
$$;

-- Fixture roles ---------------------------------------------------------------
do $$
declare
  v_super uuid := current_setting('org_test.super')::uuid;
begin
  perform org_test.grant_role(v_super, 'super_admin', null, 'org test super admin');
end;
$$;

-- Fixture branches ------------------------------------------------------------
do $$
declare
  v_super uuid := current_setting('org_test.super')::uuid;
  v_org uuid := app.default_organization_id();
  v_a uuid;
  v_b uuid;
begin
  perform org_test.as_user(v_super);
  v_a := app.create_branch('org-test-a', 'Org Test Branch A', null, null, null, v_org);
  v_b := app.create_branch('org-test-b', 'Org Test Branch B', null, null, null, v_org);
  perform set_config('org_test.branch_a', v_a::text, true);
  perform set_config('org_test.branch_b', v_b::text, true);
end;
$$;

-- Fixture branch roles, profiles and manager placements ------------------------
do $$
declare
  v_super uuid := current_setting('org_test.super')::uuid;
  v_manager_a uuid := current_setting('org_test.manager_a')::uuid;
  v_manager_b uuid := current_setting('org_test.manager_b')::uuid;
  v_employee uuid := current_setting('org_test.employee')::uuid;
  v_a uuid := current_setting('org_test.branch_a')::uuid;
  v_b uuid := current_setting('org_test.branch_b')::uuid;
begin
  perform org_test.grant_role(v_manager_a, 'store_manager', v_a, 'org test branch A manager');
  perform org_test.grant_role(v_manager_b, 'store_manager', v_b, 'org test branch B manager');

  perform org_test.staff_profile(v_manager_a, 'ORG-A-MGR', 'Branch Manager');
  perform org_test.staff_profile(v_manager_b, 'ORG-B-MGR', 'Branch Manager');
  perform org_test.staff_profile(v_employee, 'ORG-EMP-1', 'Sales Associate');

  perform org_test.as_user(v_super);
  perform app.assign_staff_branch(v_manager_a, v_a, true, 'Manager placement');
  perform app.assign_staff_branch(v_manager_b, v_b, true, 'Manager placement');
end;
$$;

-- 1. Branch manager can onboard into their own branch and home_branch_id follows.
do $$
declare
  v_manager_a uuid := current_setting('org_test.manager_a')::uuid;
  v_employee uuid := current_setting('org_test.employee')::uuid;
  v_a uuid := current_setting('org_test.branch_a')::uuid;
  v_home uuid;
begin
  perform org_test.as_user(v_manager_a);
  perform app.assign_staff_branch(v_employee, v_a, true, 'Initial onboarding');

  select home_branch_id into v_home
  from public.staff_profiles
  where user_id = v_employee;

  perform org_test.assert(v_home = v_a, 'home_branch_id must follow the active primary assignment');
end;
$$;

-- 2. A manager cannot assign into another branch.
do $$
declare
  v_manager_b uuid := current_setting('org_test.manager_b')::uuid;
  v_employee uuid := current_setting('org_test.employee')::uuid;
  v_a uuid := current_setting('org_test.branch_a')::uuid;
begin
  perform org_test.as_user(v_manager_b);
  perform org_test.expect_error(
    format(
      'select app.assign_staff_branch(%L, %L, false, %L)',
      v_employee, v_a, 'cross-branch attempt'
    ),
    'branch manager must not assign staff in another branch'
  );
end;
$$;

-- 3. A manager cannot create branches.
do $$
declare
  v_manager_a uuid := current_setting('org_test.manager_a')::uuid;
  v_org uuid := app.default_organization_id();
begin
  perform org_test.as_user(v_manager_a);
  perform org_test.expect_error(
    format(
      'select app.create_branch(%L, %L, null, null, null, %L)',
      'org-test-forbidden', 'Forbidden Branch', v_org
    ),
    'branch manager must not create branches'
  );
end;
$$;

-- 4. Branch managers only see assignment rows in their own branch.
do $$
declare
  v_manager_a uuid := current_setting('org_test.manager_a')::uuid;
  v_manager_b uuid := current_setting('org_test.manager_b')::uuid;
  v_b uuid := current_setting('org_test.branch_b')::uuid;
  v_a uuid := current_setting('org_test.branch_a')::uuid;
  v_count integer;
begin
  perform org_test.as_user(v_manager_a);
  select count(*) into v_count
  from public.staff_branch_assignments
  where branch_id = v_b;
  perform org_test.assert(v_count = 0, 'manager A must not read branch B assignment rows');

  perform org_test.as_user(v_manager_b);
  select count(*) into v_count
  from public.staff_branch_assignments
  where branch_id = v_a;
  perform org_test.assert(v_count = 0, 'manager B must not read branch A assignment rows');
end;
$$;

-- 5. Direct home_branch_id edits are rejected.
do $$
declare
  v_super uuid := current_setting('org_test.super')::uuid;
  v_employee uuid := current_setting('org_test.employee')::uuid;
  v_b uuid := current_setting('org_test.branch_b')::uuid;
begin
  perform org_test.as_user(v_super);
  perform org_test.expect_error(
    format(
      'update public.staff_profiles set home_branch_id = %L where user_id = %L',
      v_b, v_employee
    ),
    'home_branch_id must only change through staff_branch_assignments'
  );
end;
$$;

-- 6. A transfer request is created and a source manager cannot approve it alone.
do $$
declare
  v_super uuid := current_setting('org_test.super')::uuid;
  v_employee uuid := current_setting('org_test.employee')::uuid;
  v_manager_a uuid := current_setting('org_test.manager_a')::uuid;
  v_a uuid := current_setting('org_test.branch_a')::uuid;
  v_b uuid := current_setting('org_test.branch_b')::uuid;
  v_request uuid;
begin
  perform org_test.as_user(v_super);
  perform org_test.grant_role(v_employee, 'technician', v_a, 'org test employee branch role');

  perform org_test.as_user(v_employee);
  v_request := app.request_branch_transfer(v_employee, v_b, 'Relocating to branch B');
  perform set_config('org_test.request', v_request::text, true);

  perform org_test.as_user(v_manager_a);
  perform org_test.expect_error(
    format('select app.decide_branch_transfer(%L, true, %L)', v_request, 'approved by source only'),
    'source manager must not approve a cross-branch transfer alone'
  );
end;
$$;

-- 7. Authorized management approval moves the primary branch, revokes old-branch roles.
do $$
declare
  v_super uuid := current_setting('org_test.super')::uuid;
  v_employee uuid := current_setting('org_test.employee')::uuid;
  v_a uuid := current_setting('org_test.branch_a')::uuid;
  v_b uuid := current_setting('org_test.branch_b')::uuid;
  v_request uuid := current_setting('org_test.request')::uuid;
  v_new_assignment uuid;
  v_count integer;
  v_home uuid;
begin
  perform org_test.as_user(v_super);
  v_new_assignment := app.decide_branch_transfer(v_request, true, 'Approved by management');
  perform org_test.assert(v_new_assignment is not null, 'approval must create a new assignment');

  select count(*) into v_count
  from public.staff_branch_assignments
  where user_id = v_employee and branch_id = v_a
    and status = 'active' and is_primary and end_at is null;
  perform org_test.assert(v_count = 0, 'old primary assignment must be ended');

  select count(*) into v_count
  from public.staff_branch_assignments
  where user_id = v_employee and branch_id = v_b
    and status = 'active' and is_primary and end_at is null;
  perform org_test.assert(v_count = 1, 'new primary assignment must be active');

  select home_branch_id into v_home
  from public.staff_profiles
  where user_id = v_employee;
  perform org_test.assert(v_home = v_b, 'home_branch_id must follow the transfer');

  select count(*) into v_count
  from public.user_role_assignments
  where user_id = v_employee and branch_id = v_a and revoked_at is null;
  perform org_test.assert(v_count = 0, 'old branch role assignments must be revoked');

  select count(*) into v_count
  from public.staff_branch_transfer_requests
  where id = v_request and status = 'approved' and consumed_at is not null;
  perform org_test.assert(v_count = 1, 'approved request must be consumed');
end;
$$;

-- 8. A second active primary branch is impossible; transfer workflow is required.
do $$
declare
  v_super uuid := current_setting('org_test.super')::uuid;
  v_employee uuid := current_setting('org_test.employee')::uuid;
  v_a uuid := current_setting('org_test.branch_a')::uuid;
begin
  perform org_test.as_user(v_super);
  perform org_test.expect_error(
    format(
      'select app.assign_staff_branch(%L, %L, true, %L)',
      v_employee, v_a, 'second primary attempt'
    ),
    'an employee must not have two active primary branches'
  );
end;
$$;

-- 9. Organization reads are limited to staff with a branch-scoped role.
do $$
declare
  v_manager_a uuid := current_setting('org_test.manager_a')::uuid;
  v_customer uuid := current_setting('org_test.customer')::uuid;
  v_count integer;
begin
  perform org_test.as_user(v_manager_a);
  select count(*) into v_count from public.organizations;
  perform org_test.assert(v_count = 1, 'branch manager must read their organization');

  perform org_test.as_user(v_customer);
  select count(*) into v_count from public.organizations;
  perform org_test.assert(v_count = 0, 'customer without a branch role must not enumerate organizations');
end;
$$;

rollback;
