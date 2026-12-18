# RBAC migration dependency and rollback plan

> **No production operation has been performed.** This is a local plan only. Applying any file,
> changing auth settings, or merging/pushing requires explicit CTO approval.

## 1. Dependency order

| # | Migration | Depends on | Why |
|---|---|---|---|
| 0 | `20261028130000_require_aal2_for_roles.sql` | `20261028120000` | **Optional and only if not already applied.** Must run before the legacy table is dropped. |
| 1 | `20261028120000_auth_roles_profiles.sql` | — | Creates `profiles`, enum, legacy `user_roles`. |
| 2 | `20261109120000_rbac_schema.sql` | 1 | Creates branches, roles, permissions, assignments, approvals, audit. |
| 3 | `20261109121000_rbac_seed.sql` | 2 | Seeds roles, permissions, matrix, grant rules. |
| 4 | `20261109121500_rbac_legacy_backup.sql` | 3 | Snapshots `user_roles` while it still exists. |
| 5 | `20261109122000_rbac_access.sql` | 4 | Helpers/RLS/guard/cutover. Drops `user_roles`. |
| 6 | `20261128120000_rbac_scope_hardening.sql` | 5 | Needs `roles`, assignments, policies from step 5. |
| 7 | `20261128121000_rbac_workflow_hardening.sql` | 6 | Needs `roles.scope` and hardened helpers. |
| 8 | `20261128122000_rbac_audit_and_integrity_hardening.sql` | 7 | Needs `decide_role_request` and bootstrap setting contract. |
| 9 | `20261128123000_rbac_cutover_remediation.sql` | 4, 8 | Needs snapshot and hardened guard; refuses unmapped staff rows. |
| 10 | `20261202120000_org_branch_foundation.sql` | 2, 9 | Adds organizations, `branches.organization_id`, staff branch-assignment history and the approved transfer workflow. |

Never apply step 5 without step 4, and never apply step 9 before populating the operator mapping
in `public.user_roles_legacy`.

## 2. Operator pre-flight (staging clone)

1. Confirm a restorable database backup exists and the restore path has been tested.
2. Confirm at least two staff accounts have working phone MFA (AAL2). Phone MFA is currently
   unavailable (`external.phone=false`), so this is a hard blocker for staff verification.
3. Populate canonical branches and seed `public.user_roles_legacy`:

   ```sql
   select * from public.user_roles_legacy_unmapped;

   update public.user_roles_legacy
   set branch_id = b.id, mapped = true
   from public.branches b
   where b.code = 'dar-es-salaam'
     and user_roles_legacy.role in ('admin', 'technician')
     and user_roles_legacy.user_id = '<user-id>'::uuid;
   ```

4. Re-run the unmapped query; it must return zero rows.
5. Run `supabase/tests/rbac_security_regression.sql` on the clone. It wraps itself in `ROLLBACK`,
   but treat the clone as disposable anyway.
6. CTO reviews the test output and signs off explicitly.

## 3. Apply sequence

Apply one file at a time as the project owner / migration role, not with the browser anon key.
Stop immediately on any error; do not skip a failed step.

```text
20261028130000 (only if never applied)  [obsolete]
20261028120000
20261109120000
20261109121000
20261109121500
20261109122000
20261128120000
20261128121000
20261128122000
20261128123000
20261202120000
```

Post-apply verification is in `docs/RBAC.md` §9 and the regression suite.

## 4. Rollback principles

- No new migration deletes history or drops the original reviewed files.
- Roll back in reverse order (9 → 6). Each step below is a **documented inverse**, not a command to
  run casually; rehearse on a clone first.
- Rollback of step 5 (the original access migration) requires restoring `user_roles` from the
  snapshot and restoring the original helper/policy definitions from git. Do not use `DROP CASCADE`.

### Step 9 inverse — cutover remediation

- The remediation only revoked incorrect global rows and created branch-scoped replacements.
- Mark the repaired snapshot rows however the operator needs (`mapped` may stay true).
- To undo on a clone: set `app.rbac_bootstrap='on'`, revoke rows with
  `reason = 'Remediated from legacy user_roles'` and recreate the original global rows from
  `user_roles_legacy`. Preserve audit rows documenting the undo.

### Step 8 inverse — audit/integrity

- Drop triggers: `audit_logs_no_truncate`, `audit_profile_phone`, `audit_staff_profiles`,
  `audit_approval_limits`, `audit_assignment_requests`, `audit_conflict_rules`,
  `audit_assignment_rules`, `audit_permissions`, `audit_roles`, `audit_role_permissions`,
  `audit_branches`, `audit_user_role_assignments`.
- Drop functions: `app.can_access_repair_ticket`, `app.assert_approval_limit`,
  `app.check_approval_limit`, `app.audit_row_change`, `app.write_audit`, `app.audit_user_agent`,
  `app.audit_request_id`, `app.audit_ip`, `app.prevent_audit_truncate`.
- Drop `approval_limits.branch_id`, the unique index and added constraints. Re-add the original
  cascade FKs only if the CTO accepts the original weakness.
- Restore `EXECUTE` on `public.has_role(uuid, app_role)` to `authenticated` only if reverting the
  membership-oracle fix.
- Data caveat: audit rows written while step 8 was active remain; do not delete them.

### Step 7 inverse — workflow hardening

- Drop RPCs `app.set_role_permission`, `app.revoke_role`, `app.assign_role`,
  `app.decide_role_request`, `app.request_role`, `app.assert_super_admin_quorum`.
- Restore the original `app.guard_user_role_assignment()` from
  `20261109122000_rbac_access.sql` **only** if intentionally reverting to the vulnerable baseline.
- Restore previous grants on RBAC tables for `service_role` only if required by a reviewed rollback
  decision; this reopens RBAC-04.

### Step 6 inverse — scope hardening

- Drop view `public.staff_customer_directory`.
- Restore policies `Staff read branches in scope`, `Super admins read grant rules` and
  `Super admins read conflict rules` from the original access migration.
- Drop/recreate helpers from the original access migration and drop `roles.scope` and its trigger.
  This reopens RBAC-01/05/10/12.

### Step 5/4 inverse — original cutover and snapshot

- Recreate `public.user_roles` from `public.user_roles_legacy`:

  ```sql
  create table if not exists public.user_roles (
    id uuid primary key default gen_random_uuid(),
    user_id uuid not null references auth.users (id) on delete cascade,
    role public.app_role not null,
    created_at timestamptz not null default now(),
    unique (user_id, role)
  );

  insert into public.user_roles (user_id, role, created_at)
  select user_id, role, snapshotted_at
  from public.user_roles_legacy
  on conflict (user_id, role) do nothing;
  ```

- Restore the original policies, `public.has_role`, `public.handle_new_user` and the
  `on_auth_user_created` trigger from `20261028120000_auth_roles_profiles.sql` / the access migration.
- Drop RBAC tables only after all dependent policies/triggers/functions are removed and with an
  approved data-retention decision. Never drop `user_roles_legacy` as part of a rollback.

## 5. What is deliberately not included

- No `drop table ... cascade` in any new migration.
- No edit or deletion of the three originally reviewed RBAC migration files.
- No live Supabase connection, auth-setting change, migration application, merge or push.
