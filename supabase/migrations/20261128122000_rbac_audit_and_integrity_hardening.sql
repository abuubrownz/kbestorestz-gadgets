-- KBestoreTZ: audit coverage, deletion safety and limit/ticket helpers.
--
-- Findings: RBAC-06 (audit gaps), RBAC-08/16 (refund/estimate limits),
-- RBAC-09 (business-table/ticket scope), RBAC-15 (FK deletion failures),
-- RBAC-18/19 (membership oracle and hardening/docs inconsistencies).
--
-- Forward-only. Apply AFTER 20261128121000_rbac_workflow_hardening.sql.
-- This migration does not claim to enforce refunds or repair-ticket RLS where
-- the underlying business tables do not yet exist; it installs the secure
-- helpers and documents the remaining work in docs/RBAC_RESIDUAL_RISKS.md.

begin;

-- 0. Prerequisites --------------------------------------------------------------
do $$
begin
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'app' and p.proname = 'decide_role_request'
  ) then
    raise exception 'Apply 20261128121000_rbac_workflow_hardening.sql first';
  end if;
end;
$$;

-- 1. Audit schema extensions ----------------------------------------------------
alter table public.audit_logs
  add column if not exists actor_type text not null default 'user'
    check (actor_type in ('user', 'service', 'system', 'operator')),
  add column if not exists actor_aal text,
  add column if not exists retention_class text not null default 'security'
    check (retention_class in ('security', 'financial'));

comment on column public.audit_logs.actor_type is
  'Distinguishes JWT users from system/operator writes so null auth.uid() is visible, not hidden.';
comment on column public.audit_logs.retention_class is
  'security = 2 years, financial = 7 years. Applied by app.write_audit from the action name.';

-- 2. Request-context helpers ----------------------------------------------------
create or replace function app.audit_ip()
returns inet
language plpgsql
stable
set search_path = pg_catalog
as $$
declare
  v_headers jsonb := '{}'::jsonb;
  v_value text;
begin
  begin
    v_headers := coalesce(nullif(current_setting('request.headers', true), ''), '{}')::jsonb;
  exception when others then
    v_headers := '{}'::jsonb;
  end;

  v_value := nullif(btrim(split_part(coalesce(v_headers ->> 'x-forwarded-for', ''), ',', 1)), '');
  if v_value is null then
    return null;
  end if;

  begin
    return v_value::inet;
  exception when others then
    return null;
  end;
end;
$$;

create or replace function app.audit_request_id()
returns text
language plpgsql
stable
set search_path = pg_catalog
as $$
declare
  v_headers jsonb := '{}'::jsonb;
begin
  begin
    v_headers := coalesce(nullif(current_setting('request.headers', true), ''), '{}')::jsonb;
  exception when others then
    v_headers := '{}'::jsonb;
  end;

  return coalesce(
    nullif(current_setting('request.request_id', true), ''),
    nullif(v_headers ->> 'x-request-id', ''),
    nullif(v_headers ->> 'cf-ray', '')
  );
end;
$$;

create or replace function app.audit_user_agent()
returns text
language plpgsql
stable
set search_path = pg_catalog
as $$
declare
  v_headers jsonb := '{}'::jsonb;
begin
  begin
    v_headers := coalesce(nullif(current_setting('request.headers', true), ''), '{}')::jsonb;
  exception when others then
    v_headers := '{}'::jsonb;
  end;
  return nullif(v_headers ->> 'user-agent', '');
end;
$$;

revoke all on function app.audit_ip() from public, anon, authenticated, service_role;
revoke all on function app.audit_request_id() from public, anon, authenticated, service_role;
revoke all on function app.audit_user_agent() from public, anon, authenticated, service_role;

-- 3. Single audited insert path -------------------------------------------------
create or replace function app.write_audit(
  _action text,
  _resource_type text,
  _resource_id text,
  _branch_id uuid default null,
  _before jsonb default null,
  _after jsonb default null,
  _reason text default null
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_actor_type text;
  v_aal text := coalesce(auth.jwt() ->> 'aal', 'aal1');
  v_retention text;
begin
  if v_actor is null then
    v_actor_type := case
      when current_setting('app.rbac_bootstrap', true) = 'on' then 'operator'
      else 'system'
    end;
  else
    v_actor_type := 'user';
  end if;

  v_retention := case
    when _action ~ '(refund|payment|invoice|financial|reconcile)' then 'financial'
    else 'security'
  end;

  insert into public.audit_logs (
    actor_user_id, actor_roles, actor_type, actor_aal,
    action, resource_type, resource_id, branch_id,
    before_state, after_state, reason, request_id, ip_address, user_agent,
    retention_class, outcome
  ) values (
    v_actor, app.current_roles(), v_actor_type, v_aal,
    _action, _resource_type, _resource_id, _branch_id,
    _before, _after, _reason,
    app.audit_request_id(), app.audit_ip(), app.audit_user_agent(),
    v_retention, 'success'
  );
end;
$$;

revoke all on function app.write_audit(text, text, text, uuid, jsonb, jsonb, text)
  from public, anon, authenticated, service_role;

-- 4. Generic row audit trigger --------------------------------------------------
create or replace function app.audit_row_change()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_before jsonb;
  v_after jsonb;
  v_row jsonb;
  v_id text;
  v_branch uuid;
  v_action text;
  v_resource text := coalesce(tg_argv[0], tg_table_name);
begin
  if tg_op = 'DELETE' then
    v_before := to_jsonb(old);
    v_after := null;
    v_row := v_before;
  else
    v_before := case when tg_op = 'UPDATE' then to_jsonb(old) else null end;
    v_after := to_jsonb(new);
    v_row := v_after;
  end if;

  v_id := coalesce(v_row ->> 'id', v_row ->> 'user_id', v_row ->> 'role_id');
  if v_row ? 'branch_id' then
    v_branch := nullif(v_row ->> 'branch_id', '')::uuid;
  elsif v_row ? 'home_branch_id' then
    v_branch := nullif(v_row ->> 'home_branch_id', '')::uuid;
  end if;

  v_action := case tg_op
    when 'INSERT' then v_resource || '.created'
    when 'DELETE' then v_resource || '.deleted'
    else v_resource || '.updated'
  end;

  if v_resource = 'profile' and tg_op = 'UPDATE'
     and (to_jsonb(old) ->> 'phone') is distinct from (to_jsonb(new) ->> 'phone') then
    v_action := 'profile.phone_changed';
  end if;

  perform app.write_audit(
    v_action, v_resource, v_id, v_branch, v_before, v_after, null
  );

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

revoke all on function app.audit_row_change() from public, anon, authenticated, service_role;

-- Replace the earlier narrow audit triggers with complete coverage.
drop trigger if exists audit_user_role_assignments on public.user_role_assignments;
create trigger audit_user_role_assignments
  after insert or update or delete on public.user_role_assignments
  for each row execute function app.audit_row_change();

drop trigger if exists audit_branches on public.branches;
create trigger audit_branches
  after insert or update or delete on public.branches
  for each row execute function app.audit_row_change();

drop trigger if exists audit_role_permissions on public.role_permissions;
create trigger audit_role_permissions
  after insert or update or delete on public.role_permissions
  for each row execute function app.audit_row_change();

drop trigger if exists audit_roles on public.roles;
create trigger audit_roles
  after insert or update or delete on public.roles
  for each row execute function app.audit_row_change();

drop trigger if exists audit_permissions on public.permissions;
create trigger audit_permissions
  after insert or update or delete on public.permissions
  for each row execute function app.audit_row_change();

drop trigger if exists audit_assignment_rules on public.role_assignment_rules;
create trigger audit_assignment_rules
  after insert or update or delete on public.role_assignment_rules
  for each row execute function app.audit_row_change();

drop trigger if exists audit_conflict_rules on public.role_conflict_rules;
create trigger audit_conflict_rules
  after insert or update or delete on public.role_conflict_rules
  for each row execute function app.audit_row_change();

drop trigger if exists audit_assignment_requests on public.role_assignment_requests;
create trigger audit_assignment_requests
  after insert or update or delete on public.role_assignment_requests
  for each row execute function app.audit_row_change();

drop trigger if exists audit_approval_limits on public.approval_limits;
create trigger audit_approval_limits
  after insert or update or delete on public.approval_limits
  for each row execute function app.audit_row_change();

drop trigger if exists audit_staff_profiles on public.staff_profiles;
create trigger audit_staff_profiles
  after insert or update or delete on public.staff_profiles
  for each row execute function app.audit_row_change();

drop trigger if exists audit_profile_phone on public.profiles;
create trigger audit_profile_phone
  after update on public.profiles
  for each row
  when (old.phone is distinct from new.phone)
  execute function app.audit_row_change('profile');

-- 5. Append-only including TRUNCATE ---------------------------------------------
create or replace function app.prevent_audit_truncate()
returns trigger
language plpgsql
set search_path = pg_catalog
as $$
begin
  raise exception 'audit_logs is append-only; TRUNCATE is forbidden' using errcode = '42501';
end;
$$;

drop trigger if exists audit_logs_no_truncate on public.audit_logs;
create trigger audit_logs_no_truncate
  before truncate on public.audit_logs
  for each statement execute function app.prevent_audit_truncate();

revoke all on function app.prevent_audit_truncate() from public, anon, authenticated, service_role;

-- 6. Approval-limit structure and checker (RBAC-08 / RBAC-16) -------------------
alter table public.approval_limits
  add column if not exists branch_id uuid references public.branches (id) on delete restrict;

alter table public.approval_limits drop constraint if exists approval_limits_target_check;
alter table public.approval_limits add constraint approval_limits_target_check
  check (
    (role_id is not null and user_id is null)
    or (role_id is null and user_id is not null)
  );

create unique index if not exists approval_limits_unique_scope
  on public.approval_limits (
    coalesce(role_id, '00000000-0000-0000-0000-000000000000'::uuid),
    coalesce(user_id, '00000000-0000-0000-0000-000000000000'::uuid),
    permission_code,
    currency,
    coalesce(branch_id, '00000000-0000-0000-0000-000000000000'::uuid)
  );

comment on column public.approval_limits.branch_id is
  'NULL means the limit applies in every branch; otherwise it is branch-specific.';

create or replace function app.check_approval_limit(
  _permission text,
  _amount_minor bigint,
  _branch_id uuid default null,
  _currency text default 'TZS'
)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.approval_limits l
    where l.permission_code = _permission
      and l.currency = _currency
      and l.amount_minor >= _amount_minor
      and (l.branch_id is null or l.branch_id = _branch_id)
      and (
        l.user_id = auth.uid()
        or exists (
          select 1
          from public.user_role_assignments ura
          where ura.user_id = auth.uid()
            and ura.role_id = l.role_id
            and ura.revoked_at is null
            and (ura.expires_at is null or ura.expires_at > now())
            and (ura.branch_id is null or ura.branch_id = _branch_id)
        )
      )
      and app.is_aal2()
      and app.has_permission(_permission, _branch_id)
  );
$$;

create or replace function app.assert_approval_limit(
  _permission text,
  _amount_minor bigint,
  _branch_id uuid default null,
  _currency text default 'TZS'
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if _amount_minor < 0 then
    raise exception 'Approval amount must be non-negative';
  end if;
  if not app.check_approval_limit(_permission, _amount_minor, _branch_id, _currency) then
    raise exception 'No active % approval limit covers % % in this branch',
      _permission, _amount_minor, _currency;
  end if;
end;
$$;

revoke all on function app.check_approval_limit(text, bigint, uuid, text) from public, anon, authenticated, service_role;
revoke all on function app.assert_approval_limit(text, bigint, uuid, text) from public, anon, authenticated, service_role;
grant execute on function app.check_approval_limit(text, bigint, uuid, text) to authenticated;
grant execute on function app.assert_approval_limit(text, bigint, uuid, text) to authenticated;

-- 7. Repair-ticket scope helper (RBAC-09) ---------------------------------------
create or replace function app.can_access_repair_ticket(
  _branch_id uuid,
  _assigned_technician_id uuid default null
)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select app.is_aal2()
     and _branch_id is not null
     and app.has_permission('repairs.read', _branch_id)
     and (
       app.is_super_admin()
       or app.has_permission('repairs.assign', _branch_id)
       or app.has_permission('staff.manage', _branch_id)
       or _assigned_technician_id = auth.uid()
     );
$$;

comment on function app.can_access_repair_ticket(uuid, uuid) is
  'Use in repairs RLS when the table exists: branch permission plus assigned-ticket restriction for technicians.';

revoke all on function app.can_access_repair_ticket(uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function app.can_access_repair_ticket(uuid, uuid) to authenticated;

-- 8. Remove the role-membership oracle (RBAC-18) --------------------------------
-- public.has_role(uuid, role) let any authenticated user probe any other user.
-- Own roles remain available through app.current_roles(); staff use scoped RLS
-- on user_role_assignments instead.
revoke all on function public.has_role(uuid, public.app_role) from public, anon, authenticated;
grant execute on function public.has_role(uuid, public.app_role) to service_role;

create or replace function app.has_own_role(_role_code text)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select _role_code = any (app.current_roles());
$$;

revoke all on function app.has_own_role(text) from public, anon;
grant execute on function app.has_own_role(text) to authenticated;

-- 9. Deletion-safety for approval limits (RBAC-15) ------------------------------
do $$
declare
  v_constraint text;
begin
  for v_constraint in
    select conname
    from pg_constraint
    where conrelid = 'public.approval_limits'::regclass
      and contype = 'f'
      and confrelid in ('auth.users'::regclass, 'public.roles'::regclass)
      and confdeltype = 'c'
  loop
    execute format(
      'alter table public.approval_limits drop constraint %I', v_constraint
    );
  end loop;
end;
$$;

alter table public.approval_limits
  add constraint approval_limits_user_fk
    foreign key (user_id) references auth.users (id) on delete restrict,
  add constraint approval_limits_role_fk
    foreign key (role_id) references public.roles (id) on delete restrict;

-- Audit rows themselves stay append-only for every client role.
revoke insert, update, delete, truncate on table public.audit_logs
  from public, anon, authenticated, service_role;

commit;
