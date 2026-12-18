-- KBestoreTZ: explicit role scope and consistent AAL2 (RBAC-01, RBAC-05,
-- RBAC-10, RBAC-12). Forward-only; the originally reviewed migrations are
-- unchanged. Apply AFTER 20261109122000_rbac_access.sql.
--
-- Scope values:
--   self   - customer baseline; own data only; NEVER a branch or global grant
--   branch - staff roles; branch-scoped unless a Super Admin grants globally
--   global - Super Admin only; branch_id must be NULL
--
-- A global assignment for a 'branch' role remains possible (approved decision:
-- global admin/finance only by Super Admin grant), but it is no longer the
-- default for customers, and branch helpers no longer treat customer rows as
-- branch access.

begin;

-- 1. Scope column -------------------------------------------------------------
alter table public.roles
  add column if not exists scope text not null default 'branch';

alter table public.roles drop constraint if exists roles_scope_check;
alter table public.roles add constraint roles_scope_check
  check (scope in ('self', 'branch', 'global'));

update public.roles
set scope = case code
  when 'customer' then 'self'
  when 'super_admin' then 'global'
  else 'branch'
end
where scope is distinct from case code
  when 'customer' then 'self'
  when 'super_admin' then 'global'
  else 'branch'
end;

alter table public.roles alter column scope drop default;

comment on column public.roles.scope is
  'Authorization scope: self (no branch access), branch (may be branch-scoped or globally granted by Super Admin), global (Super Admin only).';

-- 2. Scope guard: global roles cannot be branch-scoped -------------------------
create or replace function app.enforce_role_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_scope text;
begin
  select scope into v_scope from public.roles where id = new.role_id;

  if v_scope = 'global' and new.branch_id is not null then
    raise exception 'Global roles must have branch_id NULL';
  end if;
  if v_scope = 'self' and new.branch_id is not null then
    raise exception 'Self-scope roles must not carry a branch assignment';
  end if;

  return new;
end;
$$;

drop trigger if exists rbac_enforce_role_scope on public.user_role_assignments;
create trigger rbac_enforce_role_scope
  before insert or update on public.user_role_assignments
  for each row execute function app.enforce_role_scope();

revoke all on function app.enforce_role_scope() from public, anon, authenticated, service_role;

-- 3. AAL2 helper --------------------------------------------------------------
create or replace function app.is_aal2()
returns boolean
language sql
stable
set search_path = pg_catalog
as $$
  select coalesce(auth.jwt() ->> 'aal' = 'aal2', false);
$$;

revoke all on function app.is_aal2() from public, anon;
grant execute on function app.is_aal2() to authenticated, service_role;

-- 4. Rewritten helpers --------------------------------------------------------
create or replace function app.is_super_admin()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.user_role_assignments ura
    join public.roles r on r.id = ura.role_id
    where ura.user_id = auth.uid()
      and r.code = 'super_admin'
      and r.scope = 'global'
      and ura.branch_id is null
      and ura.revoked_at is null
      and (ura.expires_at is null or ura.expires_at > now())
  );
$$;

-- Alias used by the masked directory view and the workflow RPCs.
create or replace function app.is_global_super_admin()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select app.is_super_admin();
$$;

create or replace function app.has_cross_branch()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.user_role_assignments ura
    join public.roles r on r.id = ura.role_id
    join public.role_permissions rp on rp.role_id = ura.role_id
    join public.permissions p on p.id = rp.permission_id
    where ura.user_id = auth.uid()
      and p.code = 'access.cross_branch'
      and r.scope = 'global'
      and ura.branch_id is null
      and ura.revoked_at is null
      and (ura.expires_at is null or ura.expires_at > now())
  );
$$;

create or replace function app.has_permission(_permission text, _branch_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.user_role_assignments ura
    join public.roles r on r.id = ura.role_id
    join public.role_permissions rp on rp.role_id = ura.role_id
    join public.permissions p on p.id = rp.permission_id
    where ura.user_id = auth.uid()
      and p.code = _permission
      and ura.revoked_at is null
      and (ura.expires_at is null or ura.expires_at > now())
      and (
        -- Self-scope permissions are usable only for non-branch resources.
        (r.scope = 'self' and _branch_id is null)
        -- Branch staff: exact branch, or a global grant of a branch role.
        or (r.scope = 'branch' and (
              (_branch_id is not null and ura.branch_id = _branch_id)
              or (ura.branch_id is null and _branch_id is not null)
            ))
        -- Global Super Admin: every resource, branch or not.
        or (r.scope = 'global' and ura.branch_id is null)
        -- Explicit cross-branch capability applies only to non-self roles.
        or (r.scope in ('branch', 'global') and app.has_cross_branch())
      )
  );
$$;

create or replace function app.has_permission_any_branch(_permission text)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.user_role_assignments ura
    join public.roles r on r.id = ura.role_id
    join public.role_permissions rp on rp.role_id = ura.role_id
    join public.permissions p on p.id = rp.permission_id
    where ura.user_id = auth.uid()
      and p.code = _permission
      and r.scope in ('branch', 'global')
      and ura.revoked_at is null
      and (ura.expires_at is null or ura.expires_at > now())
  );
$$;

-- Replace the unsafe untyped signature with an explicit permission-gated one.
drop function if exists app.can_access_branch(uuid);

create or replace function app.can_access_branch(_permission text, _branch_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select app.is_aal2()
     and _branch_id is not null
     and app.has_permission(_permission, _branch_id);
$$;

comment on function app.can_access_branch(text, uuid) is
  'Branch gate for staff resources. Requires AAL2, a real branch id and an explicit permission; customer self-scope rows never pass.';

revoke all on function app.is_super_admin() from public, anon;
revoke all on function app.is_global_super_admin() from public, anon;
revoke all on function app.has_cross_branch() from public, anon;
revoke all on function app.has_permission(text, uuid) from public, anon;
revoke all on function app.has_permission_any_branch(text) from public, anon;
revoke all on function app.can_access_branch(text, uuid) from public, anon;
grant execute on function app.is_super_admin() to authenticated, service_role;
grant execute on function app.is_global_super_admin() to authenticated, service_role;
grant execute on function app.has_cross_branch() to authenticated, service_role;
grant execute on function app.has_permission(text, uuid) to authenticated, service_role;
grant execute on function app.has_permission_any_branch(text) to authenticated, service_role;
grant execute on function app.can_access_branch(text, uuid) to authenticated, service_role;

-- 5. AAL2 on staff/security policies -----------------------------------------
drop policy if exists "Staff read branches in scope" on public.branches;
create policy "Staff read branches in scope"
  on public.branches for select to authenticated
  using (
    app.is_aal2()
    and (
      app.has_permission('branches.read', id)
      or app.has_permission('branches.manage', null)
    )
  );

drop policy if exists "Super admins read grant rules" on public.role_assignment_rules;
create policy "Super admins read grant rules"
  on public.role_assignment_rules for select to authenticated
  using (app.is_aal2() and app.has_permission('permissions.manage', null));

drop policy if exists "Super admins read conflict rules" on public.role_conflict_rules;
create policy "Super admins read conflict rules"
  on public.role_conflict_rules for select to authenticated
  using (app.is_aal2() and app.has_permission('permissions.manage', null));

-- 6. Masked customer directory view (RBAC-12) --------------------------------
-- The existing profiles policy is deliberately kept intact so /admin/users
-- keeps working. This view is the privacy-safe read surface for future use:
-- phone is visible only to a genuinely global staff/grant holder.
create or replace view public.staff_customer_directory
with (security_invoker = true)
as
select
  p.id,
  p.full_name,
  case
    when app.is_global_super_admin()
      or app.has_permission('customers.update', null)
    then p.phone
    else null
  end as phone,
  p.created_at
from public.profiles p;

comment on view public.staff_customer_directory is
  'Masked staff read surface for customer profiles. Phone is shown only to global Super Admin or a global customers.update grant; branch staff see NULL. Use this instead of direct profiles reads when adopting RBAC-12.';

revoke all on public.staff_customer_directory from public, anon;
grant select on public.staff_customer_directory to authenticated;

commit;
