-- KBestoreTZ: preserve the legacy single-role table before the RBAC cutover.
--
-- This file MUST run after 20261109121000_rbac_seed.sql and BEFORE
-- 20261109122000_rbac_access.sql. It is a new, forward-only migration: the
-- originally reviewed migrations are left untouched (RBAC-03 / RBAC-14).
--
-- The RBAC access migration drops public.user_roles. This snapshot is the
-- rollback source and the input for the controlled branch remediation in
-- 20261128123000_rbac_cutover_remediation.sql. Nothing here deletes data.

begin;

do $$
begin
  if to_regclass('public.user_roles') is null then
    raise exception 'Apply 20261028120000_auth_roles_profiles.sql before the legacy backup migration';
  end if;
  if to_regclass('public.roles') is null then
    raise exception 'Apply 20261109120000_rbac_schema.sql before the legacy backup migration';
  end if;
end;
$$;

create table if not exists public.user_roles_legacy (
  user_id uuid not null references auth.users (id) on delete set null,
  role public.app_role not null,
  -- Filled by the operator before 20261128123000_rbac_cutover_remediation.sql.
  -- NULL means "not yet mapped"; the remediation migration refuses to run
  -- while any admin/technician row is unmapped.
  branch_id uuid references public.branches (id) on delete restrict,
  mapped boolean not null default false,
  snapshotted_at timestamptz not null default now(),
  primary key (user_id, role)
);

comment on table public.user_roles_legacy is
  'Read-only snapshot of public.user_roles taken before the RBAC cutover. Keep for rollback; branch_id must be populated for legacy staff before remediation.';

alter table public.user_roles_legacy enable row level security;
revoke all on table public.user_roles_legacy from public, anon, authenticated, service_role;
-- No policies: only the table owner (project owner / migration role) may read
-- or update the mapping. This is intentional break-glass data, not app data.

insert into public.user_roles_legacy (user_id, role)
select ur.user_id, ur.role
from public.user_roles ur
on conflict (user_id, role) do nothing;

-- Operator-facing helper: lists only the rows that still need a branch.
create or replace view public.user_roles_legacy_unmapped as
select l.user_id, l.role, l.snapshotted_at
from public.user_roles_legacy l
where l.role in ('admin', 'technician')
  and (l.branch_id is null or l.mapped is not true);

revoke all on public.user_roles_legacy_unmapped from public, anon, authenticated, service_role;
grant select on public.user_roles_legacy_unmapped to service_role;

do $$
declare
  v_pending integer;
begin
  select count(*) into v_pending from public.user_roles_legacy_unmapped;
  raise notice 'RBAC legacy snapshot: % rows; % staff rows need branch mapping before cutover remediation',
    (select count(*) from public.user_roles_legacy), v_pending;
end;
$$;

commit;
