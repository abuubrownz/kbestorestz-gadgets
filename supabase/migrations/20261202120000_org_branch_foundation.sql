-- KBestoreTZ: organization, branch and employee-assignment foundation.
--
-- Approved business rules encoded here:
--   * One KBestoreTZ organization owns multiple branches.
--   * Branch Managers remain branch-scoped through existing role assignments and
--     staff.* permissions; this migration does not create a new authorization model.
--   * A change of an employee's active primary branch is a transfer and requires
--     authenticated management approval for both the source and target branch.
--
-- Forward-only. Apply AFTER 20261128123000_rbac_cutover_remediation.sql.
-- No existing table is dropped and no existing RLS policy is weakened.
--
-- The existing public.branches and public.staff_profiles tables are extended in
-- place. The existing public.user_role_assignments remains the authorization
-- source; staff_branch_assignments records employment placement only.

begin;

-- 0. Prerequisites --------------------------------------------------------------
do $$
begin
  if to_regclass('public.branches') is null
     or to_regclass('public.staff_profiles') is null
     or to_regclass('public.user_role_assignments') is null then
    raise exception 'Apply the RBAC schema and access migrations first';
  end if;
  if to_regprocedure('app.is_aal2()') is null
     or to_regprocedure('app.has_permission(text,uuid)') is null then
    raise exception 'Apply 20261128120000_rbac_scope_hardening.sql first';
  end if;
  if to_regprocedure('app.write_audit(text,text,text,uuid,jsonb,jsonb,text)') is null
     or to_regprocedure('app.audit_row_change()') is null then
    raise exception 'Apply 20261128122000_rbac_audit_and_integrity_hardening.sql first';
  end if;
end;
$$;

-- A Branch Manager must never hold a global store_manager grant: that would give
-- access to every branch. Refuse to apply until the operator has converted any
-- legacy global rows to explicit branch assignments.
do $$
declare
  v_global_managers integer;
begin
  select count(*) into v_global_managers
  from public.user_role_assignments ura
  join public.roles r on r.id = ura.role_id
  where r.code = 'store_manager'
    and ura.branch_id is null
    and ura.revoked_at is null
    and (ura.expires_at is null or ura.expires_at > now());

  if v_global_managers > 0 then
    raise exception
      'Found % active global store_manager assignment(s). Branch Managers must be branch-scoped; convert them before applying this migration',
      v_global_managers;
  end if;
end;
$$;

-- 1. Organizations ---------------------------------------------------------------
create table if not exists public.organizations (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[a-z0-9][a-z0-9-]{1,30}$'),
  name text not null check (length(btrim(name)) > 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.organizations is
  'Legal/operating organization. KBestoreTZ currently has exactly one active organization; branches belong to it.';

drop trigger if exists organizations_set_updated_at on public.organizations;
create trigger organizations_set_updated_at
  before update on public.organizations
  for each row execute function app.set_updated_at();

insert into public.organizations (code, name, is_active)
values ('kbestore-tz', 'KBestoreTZ', true)
on conflict (code) do update
  set name = excluded.name,
      is_active = excluded.is_active;

-- The single approved organization is used as the default for legacy/manual branch
-- inserts. Once a second organization exists, callers must pass organization_id
-- explicitly to app.create_branch.
create or replace function app.default_organization_id()
returns uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select id
  from public.organizations
  where is_active
  order by created_at asc, id asc
  limit 1;
$$;

comment on function app.default_organization_id() is
  'Returns the first active organization for the current single-organization deployment.';

revoke all on function app.default_organization_id() from public, anon;
grant execute on function app.default_organization_id() to authenticated, service_role;

-- 2. Attach branches to an organization ------------------------------------------
alter table public.branches
  add column if not exists organization_id uuid;

update public.branches
set organization_id = app.default_organization_id()
where organization_id is null;

alter table public.branches
  alter column organization_id set default app.default_organization_id();

alter table public.branches
  alter column organization_id set not null;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conname = 'branches_organization_id_fkey'
      and conrelid = 'public.branches'::regclass
  ) then
    alter table public.branches
      add constraint branches_organization_id_fkey
      foreign key (organization_id) references public.organizations (id)
      on delete restrict;
  end if;
end;
$$;

create index if not exists branches_organization_id_idx
  on public.branches (organization_id);

comment on column public.branches.organization_id is
  'Owning organization. A branch never moves between organizations through normal application flows.';

-- 3. Organization membership helper ----------------------------------------------
-- Staff with an active branch-scoped role assignment can read their own organization.
-- Customers and unassigned accounts cannot enumerate organizations.
create or replace function app.has_organization_access(_organization_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select app.is_aal2()
     and _organization_id is not null
     and (
       app.is_super_admin()
       or exists (
         select 1
         from public.user_role_assignments ura
         join public.branches b on b.id = ura.branch_id
         where ura.user_id = auth.uid()
           and ura.revoked_at is null
           and (ura.expires_at is null or ura.expires_at > now())
           and b.organization_id = _organization_id
       )
     );
$$;

comment on function app.has_organization_access(uuid) is
  'True when the signed-in staff member has an active branch-scoped role in the organization.';

revoke all on function app.has_organization_access(uuid) from public, anon;
grant execute on function app.has_organization_access(uuid) to authenticated, service_role;

-- 3b. Branch Manager grants must be branch-scoped --------------------------------
-- Existing global rows are rejected by the prerequisite check above. Future inserts
-- are rejected here so app.assign_role cannot recreate the unsafe state.
create or replace function app.enforce_branch_manager_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role_code text;
begin
  select code into v_role_code from public.roles where id = new.role_id;
  if v_role_code = 'store_manager' and new.branch_id is null then
    raise exception 'Branch Manager (store_manager) assignments must be branch-scoped';
  end if;
  return new;
end;
$$;

revoke all on function app.enforce_branch_manager_scope()
  from public, anon, authenticated, service_role;

drop trigger if exists enforce_branch_manager_scope on public.user_role_assignments;
create trigger enforce_branch_manager_scope
  before insert on public.user_role_assignments
  for each row execute function app.enforce_branch_manager_scope();

-- 4. Employee branch-transfer requests -------------------------------------------
create table if not exists public.staff_branch_transfer_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete restrict,
  from_branch_id uuid not null references public.branches (id) on delete restrict,
  to_branch_id uuid not null references public.branches (id) on delete restrict,
  requested_by uuid references auth.users (id) on delete set null,
  requested_at timestamptz not null default now(),
  reason text not null check (length(btrim(reason)) >= 5),
  status text not null default 'pending'
    check (status in ('pending', 'approved', 'rejected')),
  decided_by uuid references auth.users (id) on delete set null,
  decided_at timestamptz,
  decision_note text,
  consumed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (from_branch_id <> to_branch_id),
  check (
    (status = 'pending' and decided_by is null and decided_at is null and consumed_at is null)
    or (status in ('approved', 'rejected') and decided_by is not null and decided_at is not null)
  )
);

comment on table public.staff_branch_transfer_requests is
  'Approval record for changing an employee''s active primary branch. Approval is applied by app.decide_branch_transfer, never by direct table writes.';

create unique index if not exists staff_branch_transfer_requests_one_pending
  on public.staff_branch_transfer_requests (user_id)
  where status = 'pending';

create index if not exists staff_branch_transfer_requests_from_idx
  on public.staff_branch_transfer_requests (from_branch_id, requested_at desc);

create index if not exists staff_branch_transfer_requests_to_idx
  on public.staff_branch_transfer_requests (to_branch_id, requested_at desc);

drop trigger if exists staff_branch_transfer_requests_set_updated_at
  on public.staff_branch_transfer_requests;
create trigger staff_branch_transfer_requests_set_updated_at
  before update on public.staff_branch_transfer_requests
  for each row execute function app.set_updated_at();

-- 5. Employee branch-assignment history ------------------------------------------
create table if not exists public.staff_branch_assignments (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete restrict,
  branch_id uuid not null references public.branches (id) on delete restrict,
  status text not null default 'active'
    check (status in ('active', 'ended')),
  is_primary boolean not null default false,
  start_at timestamptz not null default now(),
  end_at timestamptz,
  approved_by uuid references auth.users (id) on delete set null,
  transfer_request_id uuid references public.staff_branch_transfer_requests (id)
    on delete set null,
  reason text,
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (end_at is null or end_at >= start_at),
  check (
    (status = 'active' and end_at is null)
    or (status = 'ended' and end_at is not null)
  ),
  constraint staff_branch_assignments_transfer_request_unique
    unique (transfer_request_id)
);

comment on table public.staff_branch_assignments is
  'Employment placement history. One active primary assignment per employee; branch changes go through staff_branch_transfer_requests.';

create unique index if not exists staff_branch_assignments_one_active_primary
  on public.staff_branch_assignments (user_id)
  where status = 'active' and is_primary and end_at is null;

create unique index if not exists staff_branch_assignments_one_active_per_branch
  on public.staff_branch_assignments (user_id, branch_id)
  where status = 'active' and end_at is null;

create index if not exists staff_branch_assignments_branch_idx
  on public.staff_branch_assignments (branch_id, status);

create index if not exists staff_branch_assignments_user_idx
  on public.staff_branch_assignments (user_id, start_at desc);

drop trigger if exists staff_branch_assignments_set_updated_at
  on public.staff_branch_assignments;
create trigger staff_branch_assignments_set_updated_at
  before update on public.staff_branch_assignments
  for each row execute function app.set_updated_at();

-- Backfill existing employment records so home_branch_id is not silently orphaned
-- from the new history table. Existing rows become the initial active primary row.
insert into public.staff_branch_assignments (
  user_id, branch_id, status, is_primary, start_at, reason
)
select
  sp.user_id,
  sp.home_branch_id,
  'active',
  true,
  coalesce(sp.hired_at::timestamptz, sp.created_at, now()),
  'Backfilled from staff_profiles.home_branch_id'
from public.staff_profiles sp
where sp.home_branch_id is not null
  and not exists (
    select 1
    from public.staff_branch_assignments sba
    where sba.user_id = sp.user_id
      and sba.status = 'active'
      and sba.is_primary
      and sba.end_at is null
  );

-- 6. Assignment invariants and home-branch synchronization -----------------------
create or replace function app.guard_staff_branch_assignment()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'Branch assignments are history; end the assignment instead of deleting it'
      using errcode = '42501';
  end if;

  if not exists (
    select 1 from public.staff_profiles where user_id = new.user_id
  ) then
    raise exception 'Create the staff profile before assigning a branch';
  end if;

  if tg_op = 'UPDATE' then
    if new.user_id is distinct from old.user_id
       or new.branch_id is distinct from old.branch_id
       or new.start_at is distinct from old.start_at then
      raise exception 'End the existing assignment and create a new one instead of changing employee, branch or start date';
    end if;
    if old.status = 'ended' and new.status = 'active' then
      raise exception 'An ended assignment cannot be reactivated';
    end if;
  end if;

  if new.status = 'active' and new.end_at is not null then
    raise exception 'An active assignment must not have end_at';
  end if;
  if new.status = 'ended' and new.end_at is null then
    raise exception 'An ended assignment must have end_at';
  end if;

  return new;
end;
$$;

revoke all on function app.guard_staff_branch_assignment()
  from public, anon, authenticated, service_role;

drop trigger if exists guard_staff_branch_assignments on public.staff_branch_assignments;
create trigger guard_staff_branch_assignments
  before insert or update or delete on public.staff_branch_assignments
  for each row execute function app.guard_staff_branch_assignment();

create or replace function app.sync_staff_home_branch()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_was_primary boolean := false;
  v_is_primary boolean := false;
begin
  if tg_op in ('UPDATE', 'DELETE') then
    v_was_primary := old.is_primary and old.status = 'active' and old.end_at is null;
  end if;
  if tg_op in ('INSERT', 'UPDATE') then
    v_is_primary := new.is_primary and new.status = 'active' and new.end_at is null;
  end if;

  -- Mark the compatibility field as definer-maintained so the before-update guard
  -- on staff_profiles accepts this synchronization, but rejects direct edits.
  if v_was_primary then
    if tg_op = 'DELETE'
       or not v_is_primary
       or new.branch_id is distinct from old.branch_id then
      perform set_config('app.staff_branch_sync', 'on', true);
      update public.staff_profiles
      set home_branch_id = (
        select sba.branch_id
        from public.staff_branch_assignments sba
        where sba.user_id = old.user_id
          and sba.status = 'active'
          and sba.is_primary
          and sba.end_at is null
        order by sba.start_at desc, sba.created_at desc
        limit 1
      )
      where user_id = old.user_id;
      perform set_config('app.staff_branch_sync', '', true);
    end if;
  end if;

  if v_is_primary then
    if tg_op = 'INSERT'
       or not v_was_primary
       or new.branch_id is distinct from old.branch_id then
      perform set_config('app.staff_branch_sync', 'on', true);
      update public.staff_profiles
      set home_branch_id = new.branch_id
      where user_id = new.user_id;
      if not found then
        raise exception 'Staff profile missing for branch assignment';
      end if;
      perform set_config('app.staff_branch_sync', '', true);
    end if;
  end if;

  return null;
end;
$$;

revoke all on function app.sync_staff_home_branch()
  from public, anon, authenticated, service_role;

drop trigger if exists sync_staff_home_branch on public.staff_branch_assignments;
create trigger sync_staff_home_branch
  after insert or update or delete on public.staff_branch_assignments
  for each row execute function app.sync_staff_home_branch();

create or replace function app.guard_staff_home_branch()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    if new.home_branch_id is not null
       and coalesce(current_setting('app.staff_branch_sync', true), '') <> 'on' then
      raise exception 'Create the staff profile without a home branch, then assign a branch'
        using errcode = '42501';
    end if;
    return new;
  end if;

  if new.home_branch_id is distinct from old.home_branch_id
     and coalesce(current_setting('app.staff_branch_sync', true), '') <> 'on' then
    raise exception 'home_branch_id is managed by staff_branch_assignments; use the transfer workflow'
      using errcode = '42501';
  end if;
  return new;
end;
$$;

revoke all on function app.guard_staff_home_branch()
  from public, anon, authenticated, service_role;

drop trigger if exists guard_staff_home_branch on public.staff_profiles;
create trigger guard_staff_home_branch
  before insert or update on public.staff_profiles
  for each row execute function app.guard_staff_home_branch();

-- Branch Managers may create an unassigned staff record (home_branch_id NULL) and
-- then place it through app.assign_staff_branch, which checks staff.manage for the
-- target branch. Existing scoped insert/update policies remain unchanged.
drop policy if exists "Staff create unassigned employment records" on public.staff_profiles;
create policy "Staff create unassigned employment records"
  on public.staff_profiles for insert to authenticated
  with check (
    app.is_aal2()
    and home_branch_id is null
    and app.has_permission_any_branch('staff.manage')
  );

-- 7. Row-level security -----------------------------------------------------------
alter table public.organizations enable row level security;
revoke all on table public.organizations from public, anon, authenticated, service_role;
grant select on table public.organizations to authenticated, service_role;

drop policy if exists "Organization members read their organization" on public.organizations;
create policy "Organization members read their organization"
  on public.organizations for select to authenticated
  using (app.has_organization_access(id));

alter table public.staff_branch_assignments enable row level security;
revoke all on table public.staff_branch_assignments from public, anon, authenticated, service_role;
grant select on table public.staff_branch_assignments to authenticated, service_role;

drop policy if exists "Staff read their own branch assignments" on public.staff_branch_assignments;
create policy "Staff read their own branch assignments"
  on public.staff_branch_assignments for select to authenticated
  using (user_id = auth.uid());

drop policy if exists "Staff read branch assignments in scope" on public.staff_branch_assignments;
create policy "Staff read branch assignments in scope"
  on public.staff_branch_assignments for select to authenticated
  using (
    app.is_aal2()
    and app.has_permission('staff.read', branch_id)
  );

alter table public.staff_branch_transfer_requests enable row level security;
revoke all on table public.staff_branch_transfer_requests
  from public, anon, authenticated, service_role;
grant select on table public.staff_branch_transfer_requests to authenticated, service_role;

drop policy if exists "Staff read their own transfer requests" on public.staff_branch_transfer_requests;
create policy "Staff read their own transfer requests"
  on public.staff_branch_transfer_requests for select to authenticated
  using (user_id = auth.uid() or requested_by = auth.uid());

drop policy if exists "Staff read transfer requests in scope" on public.staff_branch_transfer_requests;
create policy "Staff read transfer requests in scope"
  on public.staff_branch_transfer_requests for select to authenticated
  using (
    app.is_aal2()
    and (
      app.has_permission('staff.read', from_branch_id)
      or app.has_permission('staff.read', to_branch_id)
    )
  );

-- 8. Branch management RPCs -------------------------------------------------------
create or replace function app.create_branch(
  _code text,
  _name text,
  _address text default null,
  _phone text default null,
  _timezone text default 'Africa/Dar_es_Salaam',
  _organization_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_org uuid := coalesce(_organization_id, app.default_organization_id());
  v_code text := lower(btrim(_code));
  v_id uuid;
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() then raise exception 'AAL2 required'; end if;
  if not (app.is_super_admin() or app.has_permission('branches.manage', null)) then
    raise exception 'branches.manage is required to create branches';
  end if;
  if v_org is null or not exists (
    select 1 from public.organizations where id = v_org and is_active
  ) then
    raise exception 'Active organization not found';
  end if;
  if v_code is null or v_code !~ '^[a-z0-9][a-z0-9-]{1,30}$' then
    raise exception 'Branch code must match ^[a-z0-9][a-z0-9-]{1,30}$';
  end if;
  if _name is null or length(btrim(_name)) = 0 then
    raise exception 'Branch name is required';
  end if;

  insert into public.branches (
    organization_id, code, name, address, phone, timezone
  ) values (
    v_org,
    v_code,
    btrim(_name),
    nullif(btrim(coalesce(_address, '')), ''),
    nullif(btrim(coalesce(_phone, '')), ''),
    coalesce(nullif(btrim(coalesce(_timezone, '')), ''), 'Africa/Dar_es_Salaam')
  )
  returning id into v_id;

  return v_id;
end;
$$;

create or replace function app.update_branch(
  _branch_id uuid,
  _name text,
  _address text default null,
  _phone text default null,
  _timezone text default null
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() then raise exception 'AAL2 required'; end if;
  if not (app.is_super_admin() or app.has_permission('branches.manage', null)) then
    raise exception 'branches.manage is required to update branches';
  end if;
  if _name is null or length(btrim(_name)) = 0 then
    raise exception 'Branch name is required';
  end if;
  if not exists (select 1 from public.branches where id = _branch_id) then
    raise exception 'Branch not found';
  end if;

  update public.branches
  set name = btrim(_name),
      address = nullif(btrim(coalesce(_address, '')), ''),
      phone = nullif(btrim(coalesce(_phone, '')), ''),
      timezone = coalesce(nullif(btrim(coalesce(_timezone, '')), ''), timezone)
  where id = _branch_id;
end;
$$;

create or replace function app.set_branch_active(
  _branch_id uuid,
  _is_active boolean
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() then raise exception 'AAL2 required'; end if;
  if not (app.is_super_admin() or app.has_permission('branches.manage', null)) then
    raise exception 'branches.manage is required to change branch status';
  end if;
  if _is_active is null then
    raise exception 'Branch active flag is required';
  end if;
  if not exists (select 1 from public.branches where id = _branch_id) then
    raise exception 'Branch not found';
  end if;

  if not _is_active then
    if exists (
      select 1
      from public.staff_branch_assignments
      where branch_id = _branch_id
        and status = 'active'
        and end_at is null
    ) then
      raise exception 'End active staff assignments before deactivating this branch';
    end if;
    if exists (
      select 1
      from public.user_role_assignments
      where branch_id = _branch_id
        and revoked_at is null
        and (expires_at is null or expires_at > now())
    ) then
      raise exception 'Revoke active branch role assignments before deactivating this branch';
    end if;
  end if;

  update public.branches
  set is_active = _is_active
  where id = _branch_id;
end;
$$;

-- 9. Employee assignment RPCs -----------------------------------------------------
create or replace function app.assign_staff_branch(
  _user_id uuid,
  _branch_id uuid,
  _is_primary boolean default false,
  _reason text default null
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_id uuid;
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() then raise exception 'AAL2 required'; end if;
  if _user_id = v_actor then raise exception 'Self-assignment of a branch is forbidden'; end if;
  if _is_primary is null then raise exception 'Primary-branch flag is required'; end if;
  if not (app.is_super_admin() or app.has_permission('staff.manage', _branch_id)) then
    raise exception 'staff.manage is required for the target branch';
  end if;
  if not exists (select 1 from public.staff_profiles where user_id = _user_id) then
    raise exception 'Create the staff profile before assigning a branch';
  end if;
  if not exists (
    select 1 from public.branches where id = _branch_id and is_active
  ) then
    raise exception 'Active branch not found';
  end if;

  if _is_primary then
    if exists (
      select 1
      from public.staff_branch_assignments
      where user_id = _user_id
        and status = 'active'
        and is_primary
        and end_at is null
    ) then
      raise exception 'Employee already has an active primary branch; use the transfer workflow';
    end if;
    if exists (
      select 1
      from public.staff_branch_assignments
      where user_id = _user_id
        and status = 'active'
        and end_at is null
        and branch_id <> _branch_id
    ) then
      raise exception 'Employee already has an active assignment in another branch; use the transfer workflow';
    end if;
  end if;

  insert into public.staff_branch_assignments (
    user_id, branch_id, status, is_primary, start_at,
    approved_by, reason, created_by
  ) values (
    _user_id, _branch_id, 'active', _is_primary, now(),
    v_actor, nullif(btrim(coalesce(_reason, '')), ''), v_actor
  )
  returning id into v_id;

  return v_id;
end;
$$;

create or replace function app.end_staff_branch_assignment(
  _assignment_id uuid,
  _reason text default null
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_assignment public.staff_branch_assignments%rowtype;
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() then raise exception 'AAL2 required'; end if;

  select * into v_assignment
  from public.staff_branch_assignments
  where id = _assignment_id
  for update;

  if not found then raise exception 'Branch assignment not found'; end if;
  if v_assignment.status = 'ended' then raise exception 'Assignment already ended'; end if;
  if v_assignment.user_id = v_actor then raise exception 'Cannot end your own branch assignment'; end if;
  if not (
    app.is_super_admin()
    or app.has_permission('staff.manage', v_assignment.branch_id)
  ) then
    raise exception 'staff.manage is required for this branch';
  end if;

  update public.staff_branch_assignments
  set status = 'ended',
      end_at = now(),
      reason = coalesce(nullif(btrim(coalesce(_reason, '')), ''), reason)
  where id = _assignment_id;
end;
$$;

create or replace function app.request_branch_transfer(
  _user_id uuid,
  _to_branch_id uuid,
  _reason text,
  _from_branch_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_from uuid;
  v_from_org uuid;
  v_to_org uuid;
  v_request_id uuid;
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() then raise exception 'AAL2 required'; end if;
  if length(btrim(coalesce(_reason, ''))) < 5 then
    raise exception 'A reason of at least 5 characters is required';
  end if;
  if not exists (select 1 from public.staff_profiles where user_id = _user_id) then
    raise exception 'Staff profile not found';
  end if;
  if not exists (
    select 1 from public.branches where id = _to_branch_id and is_active
  ) then
    raise exception 'Active target branch not found';
  end if;

  select branch_id into v_from
  from public.staff_branch_assignments
  where user_id = _user_id
    and status = 'active'
    and is_primary
    and end_at is null
  order by start_at desc, created_at desc
  limit 1;

  if v_from is null then
    select home_branch_id into v_from
    from public.staff_profiles
    where user_id = _user_id;
  end if;

  if _from_branch_id is not null then
    if v_from is not null and v_from <> _from_branch_id then
      raise exception 'From-branch does not match the employee''s current primary branch';
    end if;
    v_from := _from_branch_id;
  end if;

  if v_from is null then
    raise exception 'Current branch is required before requesting a transfer';
  end if;
  if v_from = _to_branch_id then
    raise exception 'Source and target branches must differ';
  end if;

  select organization_id into v_from_org from public.branches where id = v_from;
  select organization_id into v_to_org from public.branches where id = _to_branch_id;
  if v_from_org is null or v_to_org is null or v_from_org <> v_to_org then
    raise exception 'Source and target branches must belong to the same organization';
  end if;

  if not (
    app.is_super_admin()
    or _user_id = v_actor
    or app.has_permission('staff.manage', v_from)
    or app.has_permission('staff.manage', _to_branch_id)
  ) then
    raise exception 'No authority to request a transfer for this employee';
  end if;

  if exists (
    select 1
    from public.staff_branch_transfer_requests
    where user_id = _user_id
      and status = 'pending'
  ) then
    raise exception 'A pending transfer request already exists for this employee';
  end if;

  insert into public.staff_branch_transfer_requests (
    user_id, from_branch_id, to_branch_id, requested_by, reason, status
  ) values (
    _user_id, v_from, _to_branch_id, v_actor, btrim(_reason), 'pending'
  )
  returning id into v_request_id;

  return v_request_id;
end;
$$;

create or replace function app.decide_branch_transfer(
  _request_id uuid,
  _approve boolean,
  _note text default null
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_req public.staff_branch_transfer_requests%rowtype;
  v_assignment_id uuid;
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() then raise exception 'AAL2 required'; end if;
  if _approve is null then raise exception 'Approval decision is required'; end if;

  select * into v_req
  from public.staff_branch_transfer_requests
  where id = _request_id
  for update;

  if not found then raise exception 'Transfer request not found'; end if;
  if v_req.status <> 'pending' then raise exception 'Transfer request already decided'; end if;
  if v_req.requested_by = v_actor or v_req.user_id = v_actor then
    raise exception 'Cannot decide your own transfer request';
  end if;

  if _approve then
    -- A transfer changes access to two branches, so approval requires authority
    -- over both. A single branch manager cannot approve a cross-branch move.
    if not (
      app.is_super_admin()
      or (
        app.has_permission('staff.manage', v_req.from_branch_id)
        and app.has_permission('staff.manage', v_req.to_branch_id)
      )
    ) then
      raise exception 'Approval requires staff.manage on both the source and target branch';
    end if;
    if not exists (
      select 1 from public.branches where id = v_req.to_branch_id and is_active
    ) then
      raise exception 'Target branch is not active';
    end if;
    if exists (
      select 1
      from public.staff_branch_assignments
      where user_id = v_req.user_id
        and status = 'active'
        and is_primary
        and end_at is null
        and branch_id <> v_req.from_branch_id
    ) then
      raise exception 'Employee primary branch changed after the request; create a new request';
    end if;
    if exists (
      select 1
      from public.staff_branch_assignments
      where user_id = v_req.user_id
        and branch_id = v_req.to_branch_id
        and status = 'active'
        and end_at is null
    ) then
      raise exception 'Employee already has an active assignment in the target branch';
    end if;

    -- Close every active placement at the old branch. The history rows are retained.
    update public.staff_branch_assignments
    set status = 'ended',
        end_at = now(),
        reason = coalesce(reason, '') || ' | ended by approved transfer ' || v_req.id::text
    where user_id = v_req.user_id
      and branch_id = v_req.from_branch_id
      and status = 'active'
      and end_at is null;

    -- Fail closed: old branch-scoped roles do not follow the employee. An
    -- administrator must grant the correct roles in the target branch.
    update public.user_role_assignments
    set revoked_at = now(),
        revoked_by = v_actor
    where user_id = v_req.user_id
      and branch_id = v_req.from_branch_id
      and revoked_at is null;

    insert into public.staff_branch_assignments (
      user_id, branch_id, status, is_primary, start_at,
      approved_by, transfer_request_id, reason, created_by
    ) values (
      v_req.user_id, v_req.to_branch_id, 'active', true, now(),
      v_actor, v_req.id, v_req.reason, v_req.requested_by
    )
    returning id into v_assignment_id;

    update public.staff_branch_transfer_requests
    set status = 'approved',
        decided_by = v_actor,
        decided_at = now(),
        decision_note = nullif(btrim(coalesce(_note, '')), ''),
        consumed_at = now()
    where id = _request_id;

    return v_assignment_id;
  end if;

  if not (
    app.is_super_admin()
    or app.has_permission('staff.manage', v_req.from_branch_id)
    or app.has_permission('staff.manage', v_req.to_branch_id)
  ) then
    raise exception 'No authority to reject this transfer request';
  end if;

  update public.staff_branch_transfer_requests
  set status = 'rejected',
      decided_by = v_actor,
      decided_at = now(),
      decision_note = nullif(btrim(coalesce(_note, '')), '')
  where id = _request_id;

  return null;
end;
$$;

revoke all on function app.create_branch(text, text, text, text, text, uuid)
  from public, anon;
revoke all on function app.update_branch(uuid, text, text, text, text)
  from public, anon;
revoke all on function app.set_branch_active(uuid, boolean)
  from public, anon;
revoke all on function app.assign_staff_branch(uuid, uuid, boolean, text)
  from public, anon;
revoke all on function app.end_staff_branch_assignment(uuid, text)
  from public, anon;
revoke all on function app.request_branch_transfer(uuid, uuid, text, uuid)
  from public, anon;
revoke all on function app.decide_branch_transfer(uuid, boolean, text)
  from public, anon;

grant execute on function app.create_branch(text, text, text, text, text, uuid)
  to authenticated;
grant execute on function app.update_branch(uuid, text, text, text, text)
  to authenticated;
grant execute on function app.set_branch_active(uuid, boolean)
  to authenticated;
grant execute on function app.assign_staff_branch(uuid, uuid, boolean, text)
  to authenticated;
grant execute on function app.end_staff_branch_assignment(uuid, text)
  to authenticated;
grant execute on function app.request_branch_transfer(uuid, uuid, text, uuid)
  to authenticated;
grant execute on function app.decide_branch_transfer(uuid, boolean, text)
  to authenticated;

-- 10. Audit coverage --------------------------------------------------------------
drop trigger if exists audit_organizations on public.organizations;
create trigger audit_organizations
  after insert or update or delete on public.organizations
  for each row execute function app.audit_row_change();

drop trigger if exists audit_staff_branch_assignments on public.staff_branch_assignments;
create trigger audit_staff_branch_assignments
  after insert or update or delete on public.staff_branch_assignments
  for each row execute function app.audit_row_change();

drop trigger if exists audit_staff_branch_transfer_requests
  on public.staff_branch_transfer_requests;
create trigger audit_staff_branch_transfer_requests
  after insert or update or delete on public.staff_branch_transfer_requests
  for each row execute function app.audit_row_change();

commit;
