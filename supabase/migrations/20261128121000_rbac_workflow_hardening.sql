-- KBestoreTZ: secure role-assignment workflow hardening.
--
-- Findings: RBAC-02 (self-approvable approval), RBAC-04 (service-role/null-auth
-- bypass), RBAC-07 (last Super Admin lockout), RBAC-11 (expired assignment
-- reactivation), RBAC-17 (no secure workflow/RPC).
--
-- Forward-only. Apply AFTER 20261128120000_rbac_scope_hardening.sql. The
-- original reviewed migrations are unchanged. All authority is derived from
-- auth.uid() inside SECURITY DEFINER functions; no client-supplied actor or
-- role identity is trusted.
--
-- Note on null auth.uid(): the signup trigger legitimately inserts the customer
-- baseline with no JWT. That narrow path is allowed explicitly; every other
-- null-actor write is rejected. A named operator setting
-- (app.rbac_bootstrap='on') is available for documented break-glass bootstrap
-- only, and service_role has had direct write grants revoked below.

begin;

-- 0. Prerequisites --------------------------------------------------------------
do $$
begin
  if to_regclass('public.user_role_assignments') is null then
    raise exception 'Apply 20261109122000_rbac_access.sql before workflow hardening';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'roles' and column_name = 'scope'
  ) then
    raise exception 'Apply 20261128120000_rbac_scope_hardening.sql before workflow hardening';
  end if;
end;
$$;

-- 1. Approval request integrity -------------------------------------------------
alter table public.role_assignment_requests
  add column if not exists expires_at timestamptz,
  add column if not exists consumed_at timestamptz;

update public.role_assignment_requests
set expires_at = requested_at + interval '7 days'
where expires_at is null;

alter table public.role_assignment_requests
  alter column expires_at set default (now() + interval '7 days');
alter table public.role_assignment_requests
  alter column expires_at set not null;

alter table public.role_assignment_requests drop constraint if exists role_assignment_requests_approval_integrity_check;
alter table public.role_assignment_requests add constraint role_assignment_requests_approval_integrity_check
  check (
    (status = 'pending' and decided_by is null and decided_at is null
      and consumed_at is null)
    or (status = 'approved' and decided_by is not null and decided_at is not null
      and decided_by <> requested_by and decided_by <> target_user_id)
    or (status = 'rejected' and decided_by is not null and decided_at is not null
      and decided_by <> requested_by)
    or (status = 'expired' and consumed_at is null)
  );

comment on column public.role_assignment_requests.expires_at is
  'Approval expires seven days after request; stale approvals cannot authorize assignments.';
comment on column public.role_assignment_requests.consumed_at is
  'Set atomically by app.assign_role; an approval is single-use.';

-- 2. Grant-rule structure: scoped ceilings --------------------------------------
alter table public.role_assignment_rules
  add column if not exists branch_id uuid references public.branches (id) on delete cascade,
  add column if not exists max_rank integer;

update public.role_assignment_rules rar
set max_rank = r.rank
from public.roles r
where r.id = rar.target_role_id
  and rar.max_rank is null;

alter table public.role_assignment_rules drop constraint if exists role_assignment_rules_max_rank_check;
alter table public.role_assignment_rules add constraint role_assignment_rules_max_rank_check
  check (max_rank is null or max_rank between 0 and 1000);

comment on column public.role_assignment_rules.branch_id is
  'NULL means the ceiling applies to every branch; otherwise only the named branch.';
comment on column public.role_assignment_rules.max_rank is
  'Maximum actor rank allowed to grant this role. Defaults to the target role rank.';

-- 3. Super Admin quorum (serialized with an advisory lock) ----------------------
create or replace function app.assert_super_admin_quorum(_user_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_remaining integer;
begin
  -- Serializes concurrent revocations/deletions so two operators cannot each
  -- believe the other Super Admin remains (RBAC-07).
  perform pg_advisory_xact_lock(hashtext('kbestoretz_rbac_super_admin_quorum'));

  select count(distinct ura.user_id) into v_remaining
  from public.user_role_assignments ura
  join public.roles r on r.id = ura.role_id
  where r.code = 'super_admin'
    and r.scope = 'global'
    and ura.branch_id is null
    and ura.revoked_at is null
    and (ura.expires_at is null or ura.expires_at > now())
    and ura.user_id <> _user_id;

  if v_remaining < 1 then
    raise exception 'Cannot revoke or delete the last active global Super Admin';
  end if;
end;
$$;

revoke all on function app.assert_super_admin_quorum(uuid) from public, anon, authenticated, service_role;

-- 4. Rewritten assignment guard -------------------------------------------------
create or replace function app.guard_user_role_assignment()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_role_code text;
  v_role_scope text;
  v_actor_rank integer;
  v_needs_approval boolean := false;
  v_bootstrap boolean := current_setting('app.rbac_bootstrap', true) = 'on';
  v_is_signup boolean;
  v_request record;
  v_conflict record;
begin
  select code, scope into v_role_code, v_role_scope
  from public.roles where id = new.role_id;

  if tg_op = 'DELETE' then
    -- Cascade deletes from auth.users arrive with no JWT. The quorum must still
    -- hold, so active global Super Admins can never be silently removed.
    if exists (
      select 1 from public.user_role_assignments ura
      join public.roles r on r.id = ura.role_id
      where ura.id = old.id
        and r.code = 'super_admin'
        and r.scope = 'global'
        and ura.branch_id is null
        and ura.revoked_at is null
        and (ura.expires_at is null or ura.expires_at > now())
    ) then
      perform app.assert_super_admin_quorum(old.user_id);
    end if;
    return old;
  end if;

  if v_role_code is null then
    raise exception 'Unknown role_id %', new.role_id;
  end if;

  -- Scope and global-grant checks run even for null-actor/migration paths.
  if v_role_code = 'super_admin' and new.branch_id is not null then
    raise exception 'super_admin cannot be branch-scoped';
  end if;
  if v_role_scope = 'self' and new.branch_id is not null then
    raise exception 'Self-scope roles must not carry a branch assignment';
  end if;

  if tg_op = 'UPDATE' then
    if new.user_id <> old.user_id
       or new.role_id <> old.role_id
       or new.branch_id is distinct from old.branch_id then
      raise exception 'Revoke and create a new assignment instead of changing user, role or branch';
    end if;
    if old.revoked_at is not null and new.revoked_at is null then
      raise exception 'A revoked assignment cannot be reactivated; create a new assignment';
    end if;
    if old.expires_at is distinct from new.expires_at then
      raise exception 'Assignment expiry cannot be changed; revoke and reassign';
    end if;
    if old.revoked_at is null
       and new.revoked_at is not null
       and v_role_code = 'super_admin'
       and v_role_scope = 'global'
       and new.branch_id is null then
      perform app.assert_super_admin_quorum(old.user_id);
    end if;

    -- Revocation is not a grant: user/role/branch changes, reactivation, expiry
    -- changes and the quorum have already been checked above. Do not require
    -- the original grant ceiling or approval again.
    return new;
  end if;

  -- Null actor: only the documented customer signup baseline, or an explicit
  -- operator bootstrap, may proceed. Service-role writes are rejected here and
  -- direct write grants are revoked below (RBAC-04).
  if v_actor is null then
    v_is_signup := tg_op = 'INSERT'
      and v_role_code = 'customer'
      and new.branch_id is null
      and coalesce(new.reason, '') = 'signup'
      and new.granted_by is null;
    if not v_is_signup and not v_bootstrap then
      raise exception 'Role assignments require an authenticated actor';
    end if;
    return new;
  end if;

  if not app.is_aal2() then
    raise exception 'AAL2 is required to change role assignments';
  end if;

  if tg_op = 'INSERT' and new.user_id = v_actor then
    raise exception 'Self-assignment of roles is forbidden';
  end if;

  if new.branch_id is null and v_role_code <> 'customer' and not app.is_super_admin() then
    raise exception 'Only a global Super Admin may create a global assignment';
  end if;

  -- Rank comes from active global staff grants only; customer self-scope rows
  -- never contribute authority.
  select max(r.rank) into v_actor_rank
  from public.user_role_assignments ura
  join public.roles r on r.id = ura.role_id
  where ura.user_id = v_actor
    and ura.revoked_at is null
    and (ura.expires_at is null or ura.expires_at > now())
    and r.scope in ('branch', 'global');

  if v_role_code = 'super_admin' then
    if not app.is_super_admin() then
      raise exception 'Only a global Super Admin may grant super_admin';
    end if;
  elsif coalesce(v_actor_rank, 0) <= (
    select rank from public.roles where id = new.role_id
  ) then
    raise exception 'Cannot assign a role at or above your own rank';
  end if;

  if not exists (
    select 1
    from public.role_assignment_rules rar
    join public.user_role_assignments ura on ura.role_id = rar.actor_role_id
    where ura.user_id = v_actor
      and ura.revoked_at is null
      and (ura.expires_at is null or ura.expires_at > now())
      and rar.target_role_id = new.role_id
      and (rar.branch_id is null or rar.branch_id = new.branch_id)
      and (rar.max_rank is null or coalesce(v_actor_rank, 0) >= rar.max_rank)
  ) then
    raise exception 'No active grant ceiling allows role % in this branch', v_role_code;
  end if;

  select coalesce(bool_or(rar.requires_approval), false) into v_needs_approval
  from public.role_assignment_rules rar
  join public.user_role_assignments ura on ura.role_id = rar.actor_role_id
  where ura.user_id = v_actor
    and ura.revoked_at is null
    and (ura.expires_at is null or ura.expires_at > now())
    and rar.target_role_id = new.role_id
    and (rar.branch_id is null or rar.branch_id = new.branch_id);

  for v_conflict in
    select cr.severity, cr.requires_super_admin, other.code as other_code
    from public.role_conflict_rules cr
    join public.roles other
      on other.id = case when cr.role_a_id = new.role_id
                         then cr.role_b_id else cr.role_a_id end
    join public.user_role_assignments held
      on held.role_id = other.id
     and held.user_id = new.user_id
     and held.revoked_at is null
     and (held.expires_at is null or held.expires_at > now())
    where cr.role_a_id = new.role_id or cr.role_b_id = new.role_id
  loop
    if v_conflict.severity = 'block' then
      raise exception 'Role % conflicts with % and is blocked', v_role_code, v_conflict.other_code;
    end if;
    if v_conflict.requires_super_admin then
      v_needs_approval := true;
    end if;
  end loop;

  if coalesce(v_needs_approval, false) then
    if new.approval_id is null then
      raise exception 'Approval is required for role %', v_role_code;
    end if;

    select * into v_request from public.role_assignment_requests
    where id = new.approval_id;

    if v_request is null
       or v_request.target_user_id <> new.user_id
       or v_request.role_id <> new.role_id
       or v_request.branch_id is not distinct from new.branch_id
       or v_request.status <> 'approved'
       or v_request.decided_by is null
       or v_request.decided_by = v_request.requested_by
       or v_request.decided_by = v_request.target_user_id
       or v_request.consumed_at is not null
       or v_request.expires_at <= now()
       or not exists (
         select 1
         from public.user_role_assignments ura
         join public.roles r on r.id = ura.role_id
         where ura.user_id = v_request.decided_by
           and r.code = 'super_admin'
           and r.scope = 'global'
           and ura.branch_id is null
           and ura.revoked_at is null
           and (ura.expires_at is null or ura.expires_at > now())
       ) then
      raise exception 'Invalid, expired, self-approved or consumed approval for role %', v_role_code;
    end if;
  end if;

  if tg_op = 'INSERT' and exists (
    select 1 from public.user_role_assignments
    where user_id = new.user_id and role_id = new.role_id and revoked_at is not null
  ) then
    raise exception 'Revoked assignment cannot be reactivated; create a new assignment';
  end if;

  return new;
end;
$$;

drop trigger if exists guard_user_role_assignments on public.user_role_assignments;
create trigger guard_user_role_assignments
  before insert or update or delete on public.user_role_assignments
  for each row execute function app.guard_user_role_assignment();

revoke all on function app.guard_user_role_assignment() from public, anon, authenticated, service_role;

-- 5. Secure workflow RPCs (RBAC-04 / RBAC-17) -----------------------------------
create or replace function app.request_role(
  _role_code text,
  _branch_id uuid default null,
  _reason text default null,
  _target_user_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_target uuid;
  v_role_id uuid;
  v_request_id uuid;
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() then raise exception 'AAL2 required'; end if;
  if length(btrim(coalesce(_reason, ''))) < 5 then
    raise exception 'A reason of at least 5 characters is required';
  end if;

  v_target := coalesce(_target_user_id, v_actor);
  select id into v_role_id from public.roles where code = _role_code;
  if v_role_id is null then raise exception 'Unknown role %', _role_code; end if;

  if v_target <> v_actor
     and not app.is_super_admin()
     and not app.has_permission('roles.assign', _branch_id) then
    raise exception 'Cannot request a role for another user';
  end if;

  insert into public.role_assignment_requests (
    target_user_id, role_id, branch_id, requested_by, reason, status, requested_at
  ) values (
    v_target, v_role_id, _branch_id, v_actor, btrim(_reason), 'pending', now()
  ) returning id into v_request_id;

  return v_request_id;
end;
$$;

create or replace function app.decide_role_request(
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
  v_req public.role_assignment_requests%rowtype;
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() or not app.is_super_admin() then
    raise exception 'AAL2 global Super Admin required';
  end if;

  select * into v_req from public.role_assignment_requests where id = _request_id for update;
  if not found then raise exception 'Request not found'; end if;
  if v_req.status <> 'pending' then raise exception 'Request already decided'; end if;
  if v_req.expires_at <= now() then raise exception 'Request expired'; end if;
  if v_req.requested_by = v_actor or v_req.target_user_id = v_actor then
    raise exception 'Cannot decide your own role request';
  end if;

  update public.role_assignment_requests
  set status = case when _approve then 'approved' else 'rejected' end,
      decided_by = v_actor,
      decided_at = now(),
      decision_note = nullif(_note, '')
  where id = _request_id;

  return _request_id;
end;
$$;

create or replace function app.assign_role(
  _user_id uuid,
  _role_code text,
  _branch_id uuid default null,
  _approval_id uuid default null,
  _reason text default null
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_role_id uuid;
  v_assignment_id uuid;
  v_req public.role_assignment_requests%rowtype;
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() then raise exception 'AAL2 required'; end if;
  if _user_id = v_actor then raise exception 'Self-assignment forbidden'; end if;

  select id into v_role_id from public.roles where code = _role_code;
  if v_role_id is null then raise exception 'Unknown role %', _role_code; end if;

  if _approval_id is not null then
    select * into v_req from public.role_assignment_requests
      where id = _approval_id for update;
    if not found
       or v_req.target_user_id <> _user_id
       or v_req.role_id <> v_role_id
       or v_req.branch_id is not distinct from _branch_id
       or v_req.status <> 'approved'
       or v_req.decided_by is null
       or v_req.consumed_at is not null
       or v_req.expires_at <= now()
       or v_req.decided_by = v_req.requested_by
       or v_req.decided_by = v_req.target_user_id then
      raise exception 'Invalid, expired, self-approved or consumed approval';
    end if;
  end if;

  -- The trigger guard repeats rank, ceiling, conflict, scope and approval checks.
  insert into public.user_role_assignments (
    user_id, role_id, branch_id, approval_id, granted_by, granted_at, reason, revoked_at
  ) values (
    _user_id, v_role_id, _branch_id, _approval_id, v_actor, now(), _reason, null
  ) returning id into v_assignment_id;

  if _approval_id is not null then
    update public.role_assignment_requests
    set consumed_at = now()
    where id = _approval_id;
  end if;

  return v_assignment_id;
end;
$$;

create or replace function app.revoke_role(_assignment_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_assignment public.user_role_assignments%rowtype;
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() then raise exception 'AAL2 required'; end if;

  select * into v_assignment from public.user_role_assignments
    where id = _assignment_id for update;
  if not found then raise exception 'Assignment not found'; end if;
  if v_assignment.revoked_at is not null then raise exception 'Already revoked'; end if;

  if not app.is_super_admin()
     and not app.has_permission('roles.assign', v_assignment.branch_id) then
    raise exception 'No authority to revoke this assignment';
  end if;

  update public.user_role_assignments
  set revoked_at = now(), revoked_by = v_actor
  where id = _assignment_id;
end;
$$;

create or replace function app.set_role_permission(
  _role_code text,
  _permission_code text,
  _enabled boolean
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor uuid := auth.uid();
  v_role_id uuid;
  v_permission_id uuid;
begin
  if v_actor is null then raise exception 'Authentication required'; end if;
  if not app.is_aal2() or not app.is_super_admin() then
    raise exception 'AAL2 global Super Admin required';
  end if;

  select id into v_role_id from public.roles where code = _role_code;
  select id into v_permission_id from public.permissions where code = _permission_code;
  if v_role_id is null or v_permission_id is null then
    raise exception 'Unknown role or permission';
  end if;

  if _enabled then
    insert into public.role_permissions (role_id, permission_id)
    values (v_role_id, v_permission_id)
    on conflict (role_id, permission_id) do nothing;
  else
    delete from public.role_permissions
    where role_id = v_role_id and permission_id = v_permission_id;
  end if;
end;
$$;

revoke all on function app.request_role(text, uuid, text, uuid) from public, anon;
revoke all on function app.decide_role_request(uuid, boolean, text) from public, anon;
revoke all on function app.assign_role(uuid, text, uuid, uuid, text) from public, anon;
revoke all on function app.revoke_role(uuid) from public, anon;
revoke all on function app.set_role_permission(text, text, boolean) from public, anon;
grant execute on function app.request_role(text, uuid, text, uuid) to authenticated;
grant execute on function app.decide_role_request(uuid, boolean, text) to authenticated;
grant execute on function app.assign_role(uuid, text, uuid, uuid, text) to authenticated;
grant execute on function app.revoke_role(uuid) to authenticated;
grant execute on function app.set_role_permission(text, text, boolean) to authenticated;

-- 6. Remove direct write surface from service_role (RBAC-04) --------------------
revoke insert, update, delete on table public.user_role_assignments from service_role;
revoke insert, update, delete on table public.role_assignment_requests from service_role;
revoke insert, update, delete on table public.role_permissions from service_role;
revoke insert, update, delete on table public.roles from service_role;
revoke insert, update, delete on table public.permissions from service_role;
revoke insert, update, delete on table public.role_assignment_rules from service_role;
revoke insert, update, delete on table public.role_conflict_rules from service_role;
grant select on table public.user_role_assignments to service_role;
grant select on table public.role_assignment_requests to service_role;

commit;
