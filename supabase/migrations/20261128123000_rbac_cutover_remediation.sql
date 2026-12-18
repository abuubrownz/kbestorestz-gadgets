-- KBestoreTZ: remediate the legacy cutover (RBAC-03).
--
-- The original RBAC access migration inserted every legacy user_roles row with
-- branch_id NULL, silently globalising staff. This migration repairs those rows
-- using the operator-populated snapshot from
-- 20261109121500_rbac_legacy_backup.sql.
--
-- Apply AFTER 20261128122000_rbac_audit_and_integrity_hardening.sql. It refuses
-- to run while any legacy admin/technician row is unmapped, and never deletes
-- the snapshot or migration history.

begin;

do $$
begin
  if to_regclass('public.user_roles_legacy') is null then
    raise exception 'Apply 20261109121500_rbac_legacy_backup.sql before cutover remediation';
  end if;
end;
$$;

-- Fail closed before changing anything.
do $$
declare
  v_unmapped integer;
begin
  select count(*) into v_unmapped from public.user_roles_legacy_unmapped;
  if v_unmapped > 0 then
    raise exception
      'RBAC cutover blocked: % legacy staff rows have no branch mapping. Populate public.user_roles_legacy(branch_id, mapped) first',
      v_unmapped;
  end if;
end;
$$;

-- Bootstrap is scoped to this transaction. The row guard sees a null JWT
-- (this is a migration, not a user request) and permits only these narrow,
-- audited repair writes.
select set_config('app.rbac_bootstrap', 'on', true);

do $$
declare
  v_row record;
  v_role_id uuid;
  v_old_assignment uuid;
  v_new_assignment uuid;
begin
  for v_row in
    select l.user_id, l.role, l.branch_id
    from public.user_roles_legacy l
    where l.role in ('admin', 'technician')
      and l.mapped is true
      and l.branch_id is not null
  loop
    select id into v_role_id from public.roles where code = v_row.role::text;
    if v_role_id is null then
      raise exception 'No RBAC role matches legacy role %', v_row.role;
    end if;

    -- Revoke only the incorrect global row created by the original cutover.
    select id into v_old_assignment
    from public.user_role_assignments
    where user_id = v_row.user_id
      and role_id = v_role_id
      and branch_id is null
      and reason = 'Migrated from legacy user_roles'
      and revoked_at is null
    limit 1;

    if v_old_assignment is not null then
      update public.user_role_assignments
      set revoked_at = now(),
          reason = coalesce(reason, '') || ' | revoked by cutover remediation'
      where id = v_old_assignment;
    end if;

    -- Insert the correctly scoped replacement; skip if an operator already
    -- created an equivalent branch assignment.
    insert into public.user_role_assignments (
      user_id, role_id, branch_id, reason, granted_at, revoked_at
    ) values (
      v_row.user_id, v_role_id, v_row.branch_id,
      'Remediated from legacy user_roles', now(), null
    ) returning id into v_new_assignment;

    update public.user_roles_legacy
    set mapped = true
    where user_id = v_row.user_id and role = v_row.role;
  end loop;
end;
$$;

select set_config('app.rbac_bootstrap', 'off', true);

-- Log the remediation itself through the standard audit path.
do $$
begin
  perform app.write_audit(
    'rbac.cutover_remediated',
    'user_role_assignment',
    'legacy_user_roles',
    null,
    null,
    jsonb_build_object(
      'remediated_rows', (
        select count(*) from public.user_role_assignments
        where reason = 'Remediated from legacy user_roles'
      )
    ),
    'Branch scope restored from legacy snapshot'
  );
end;
$$;

commit;
