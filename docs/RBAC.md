# RBAC architecture (KBestoreTZ)

Status: **design approved; database migrations written but NOT applied**. Nothing in this
document changes the live Supabase project until the migrations in §9 are run with CTO approval.

Source of truth for the permission model. It follows the Phase 1 architecture approved on
9 November 2026.

## 1. Principles

1. A **role** is a job function; a **permission** is a capability. Route and data access are decided
   by permissions, never by a role name in client code.
2. **Deny by default.** No role assignment or no matching permission means no access.
3. The browser gets a role/capability snapshot for UI only. Every sensitive action is re-authorized
   on the server.
4. **RLS is the final boundary.** A missed route guard or a tampered client cannot read or write
   rows outside policy.
5. **Branch scope is part of authorization.** A permission without valid branch scope is not access.
6. Multi-role is additive. A user gets the union of their active roles, still subject to
   separation-of-duties checks.
7. **No self-escalation.** Nobody assigns themselves a role, branch or approval.
8. Privileged actions are audited.

## 2. Roles

| Code | Name | Default scope | Purpose |
|---|---|---|---|
| `customer` | Customer | Self | Own account, orders, invoices, repairs, warranties, payments |
| `technician` | Technician | Assigned branch + assigned tickets | Diagnosis, estimates, parts, status, quality checks |
| `store_manager` | Store Manager | One branch | Branch inventory, orders, repairs, staff supervision, branch reports |
| `admin` | Administrator | One branch (global only by Super Admin grant) | Daily operations, catalogue, orders, repairs, limited staff admin |
| `finance_officer` | Finance Officer | One branch (global for reconciliation by grant) | Payment verification, invoices, refunds within limits, reconciliation |
| `super_admin` | Super Admin | Global | Staff, roles, security, branches, integrations, global reporting, audit |

Every account also holds `customer`, so staff keep self-service access to their own orders and
repairs.

Ranks: customer 10, technician 20, store manager 30, admin/finance 40, super admin 100. Rank is a
secondary control; the explicit grant rules in `role_assignment_rules` decide what an actor may
assign.

## 3. Permission catalogue

Format: `<resource>.<action>[.<qualifier>]`. Lowercase snake_case. `manage` means create/update/
cancel within scope, never "manage permissions". `own` is always explicit.

### Customer baseline (granted to `customer`)

`account.read_own`, `account.update_own`, `orders.read_own`, `invoices.read_own`,
`payments.read_own`, `warranties.read_own`, `repairs.read_own`, `repairs.book_own`,
`repairs.track_own`.

`repairs.track_own` still requires the approved **reference number + OTP** flow; being signed in is
not proof of ownership.

### Role-permission matrix

`✓` = granted; `✓*` = scoped by branch, assigned ticket, or approval limit.

| Permission | Technician | Admin | Store Manager | Finance | Super Admin |
|---|:---:|:---:|:---:|:---:|:---:|
| `customers.read` | — | ✓ | ✓ | ✓ | ✓ |
| `customers.update` | — | ✓ | ✓ | — | ✓ |
| `products.read` | ✓ | ✓ | ✓ | ✓ | ✓ |
| `products.create` | — | ✓ | — | — | ✓ |
| `products.update` | — | ✓ | — | — | ✓ |
| `inventory.read` | ✓ | ✓ | ✓ | — | ✓ |
| `inventory.adjust` | — | ✓ | ✓ | — | ✓ |
| `inventory.transfer` | — | ✓* | — | — | ✓ |
| `orders.read` | — | ✓ | ✓ | ✓ | ✓ |
| `orders.manage` | — | ✓ | ✓ | — | ✓ |
| `repairs.read` | ✓* | ✓ | ✓ | — | ✓ |
| `repairs.assign` | — | ✓ | ✓ | — | ✓ |
| `repairs.update_status` | ✓* | ✓ | ✓ | — | ✓ |
| `repairs.estimate.create` | ✓* | ✓ | ✓ | — | ✓ |
| `repairs.approve_estimate` | — | ✓ | ✓ | — | ✓ |
| `repairs.parts.manage` | ✓* | ✓ | ✓ | — | ✓ |
| `repairs.quality_check` | ✓* | ✓ | ✓ | — | ✓ |
| `warranties.read` | — | ✓ | ✓ | — | ✓ |
| `warranties.manage` | — | ✓ | ✓ | — | ✓ |
| `invoices.read` | — | ✓ | ✓ | ✓ | ✓ |
| `invoices.manage` | — | — | — | ✓ | ✓ |
| `payments.read` | — | ✓ | ✓ | ✓ | ✓ |
| `payments.verify` | — | — | — | ✓ | ✓ |
| `payments.reconcile` | — | — | — | ✓ | ✓ |
| `refunds.request` | — | ✓ | ✓ | ✓ | ✓ |
| `refunds.approve` | — | — | — | ✓* | ✓ |
| `refunds.process` | — | — | — | ✓ | ✓ |
| `reports.financial.read` | — | — | — | ✓ | ✓ |
| `reports.operational.read` | — | ✓ | ✓ | — | ✓ |
| `reports.global.read` | — | — | — | — | ✓ |
| `staff.read` | — | ✓ | ✓ | — | ✓ |
| `staff.manage` | — | ✓* | ✓* | — | ✓ |
| `roles.read` | — | ✓ | — | — | ✓ |
| `roles.assign` | — | ✓* | — | — | ✓ |
| `permissions.manage` | — | — | — | — | ✓ |
| `branches.read` | ✓ | ✓ | ✓ | ✓ | ✓ |
| `branches.manage` | — | — | — | — | ✓ |
| `audit_logs.read` | — | — | — | — | ✓ |
| `system.settings.manage` | — | — | — | — | ✓ |
| `system.integrations.manage` | — | — | — | — | ✓ |
| `access.cross_branch` | — | — | — | — | ✓ |

Notes:

- Admin `roles.assign` is limited to `technician` and `store_manager`, within the admin's branch,
  never to self and never above the actor's rank.
- Finance `refunds.approve` is limited by `approval_limits`. A requester cannot approve their own
  refund. Amounts are still a Founder decision; the table exists but is unseeded.
- `staff.manage` covers employment records and schedules, not roles.
- `access.cross_branch` applies existing base permissions across branches; it grants no new base
  capability.

## 4. Multi-role and conflicts

`user_role_assignments` is the source of truth:

```text
id, user_id, role_id, branch_id (NULL = global), granted_by, granted_at,
expires_at, revoked_at, revoked_by, reason, approval_id
```

- Active means `revoked_at IS NULL` and not expired.
- A user may hold several roles, including the same role in different branches.
- Assignments are revoked, never deleted. A partial unique index prevents duplicate active grants
  for the same user/role/branch.
- `roles.scope` is explicit: `customer = self`, staff roles = `branch`, `super_admin = global`. A
  `self` assignment can never satisfy a branch predicate; a `global` role can never carry a branch.
- Sensitive grants (`admin`, `finance_officer`, `super_admin`) require an approved, unexpired,
  unused `role_assignment_requests` row. The decider must be a different active **global** Super
  Admin at AAL2. Approvals expire after 7 days and are consumed once.
- `admin + finance_officer` and `store_manager + finance_officer` are flagged high-risk and require
  Super Admin approval.
- At least two active global Super Admins must remain. A transaction-scoped advisory lock prevents
  concurrent revocations from reducing the count below two.
- No user can assign a role to themselves. AAL2 is mandatory for every role change. The database
  trigger `app.guard_user_role_assignment` enforces these rules for all writes, including direct
  SQL and service-role attempts.
- Assignment expiry is immutable; extend access by revoking and creating a new assignment.
- All writes go through `app.request_role`, `app.decide_role_request`, `app.assign_role`,
  `app.revoke_role` and `app.set_role_permission`. Direct `INSERT/UPDATE/DELETE` grants on the RBAC
  tables have been revoked from `service_role`.

## 5. Branch model

- `branch_id = NULL` on a staff assignment means global and is Super Admin only.
- Branch-scoped staff act only in their branch. Store managers never get another branch by default.
- Branch-specific data will carry `branch_id`: inventory, orders, invoices, repairs, repair events,
  stock movements and staff home branch.
- Products stay global; stock is per `(branch_id, product_id)`.
- Cross-branch operations require the base permission **and** a global assignment or
  `access.cross_branch`, plus an audit record naming both branches.
- Customers are not branch-bound and may order from any branch.

## 6. Authorization flow

```text
Supabase Auth sign-in / OAuth / MFA
        ↓
Server verifies the session JWT
        ↓
Load active role assignments (roles + branch)
        ↓
Resolve effective permissions
        ↓
Route guard checks a permission (server-side; client guard is UX only)
        ↓
Server function checks permission + resource + branch + separation of duties
        ↓
User-scoped query → RLS enforces the final boundary
        ↓
Sensitive action → audit log
```

The JWT is trusted for identity (`sub`) and AAL, not for roles. Permissions are recomputed from the
database; a short-lived cache must be invalidated on assignment changes.

## 7. Route protection (target)

| Route | Access | Scope |
|---|---|---|
| `/account` | Any authenticated account | Self |
| `/technician` | `repairs.read` + `repairs.update_status` | Assigned branch + assigned ticket |
| `/admin` | `orders.read` + `customers.read` (or equivalent) | Assigned branch / global |
| `/manager` | `reports.operational.read` + (`orders.manage` or `inventory.adjust`) | Assigned branch only |
| `/finance` | `payments.verify` or `reports.financial.read` | Assigned branch / global |
| `/super-admin` | `roles.assign` + `permissions.manage` + `audit_logs.read` | Global |

The current `/admin` and `/technician` guards still check role names. They move to permission checks
when the server authorization layer lands. Until then they are UX only.

## 8. RLS and helpers

Helpers live in the `app` schema (not exposed through PostgREST):

- `app.current_roles()` – active role codes for `auth.uid()`.
- `app.is_aal2()` – current JWT has AAL2; required by all staff/security paths.
- `app.is_super_admin()` / `app.is_global_super_admin()` – active **global** Super Admin assignment.
- `app.has_cross_branch()` – active `access.cross_branch` grant on a non-self role.
- `app.has_permission(code, branch_id)` – branch-aware permission check. `branch_id = NULL` means a
  global-only action; `self` scope never passes a branch predicate.
- `app.has_permission_any_branch(code)` – for non-branch resources such as approval limits.
- `app.can_access_branch(permission, branch_id)` – explicit permission + AAL2 + real branch gate.
  The old untyped `app.can_access_branch(branch_id)` has been removed.
- `app.can_access_repair_ticket(branch_id, assigned_technician_id)` – branch permission plus
  assigned-ticket restriction for technicians; for use when `repairs` RLS is added.
- `app.check_approval_limit(permission, amount_minor, branch_id, currency)` /
  `app.assert_approval_limit(...)` – fail-closed limit checker for future refund flows.
- `app.has_own_role(code)` – own-role UI helper replacing the arbitrary `public.has_role(uuid, role)`
  membership probe, which is no longer executable by `authenticated`.

All are `SECURITY DEFINER` with a fixed `search_path` where they read tables. RLS policies never
trust client-supplied roles, branch ids or actor ids.

Policy summary:

| Table | Read | Write |
|---|---|---|
| `branches` | Active branches public; staff in scope | Service role / Super Admin only |
| `roles`, `permissions`, `role_permissions` | Authenticated | Service role / Super Admin only |
| `user_role_assignments` | Own rows; staff-wide at AAL2 with `staff.read` | No direct client writes |
| `staff_profiles` | Own or staff in branch at AAL2 | `staff.manage` in branch at AAL2 |
| `approval_limits` | Finance at AAL2; Super Admin | `permissions.manage` |
| `role_assignment_requests` | Target user or approver in scope | RPCs only; independent Super Admin decision |
| `audit_logs` | Super Admin at AAL2 | Append-only; definer triggers only; TRUNCATE blocked |

`public.staff_customer_directory` is the masked customer read surface: phone is visible only to a
global Super Admin or a global `customers.update` grant; branch staff see `NULL`. Direct profile
reads remain for `/admin/users` compatibility until customer/order branch ownership is available.

## 9. Migration runbook

Files, in exact order:

1. `20261028120000_auth_roles_profiles.sql` — prerequisite (`profiles`, legacy `user_roles`).
2. `20261109120000_rbac_schema.sql` — tables and constraints.
3. `20261109121000_rbac_seed.sql` — roles, permissions, matrix, grant ceilings, conflicts.
4. `20261109121500_rbac_legacy_backup.sql` — snapshot `user_roles` before the cutover.
5. `20261109122000_rbac_access.sql` — base helpers, RLS, audit triggers, role guard, legacy cutover.
6. `20261128120000_rbac_scope_hardening.sql` — `roles.scope`, AAL2, safe helpers, masked directory.
7. `20261128121000_rbac_workflow_hardening.sql` — approval integrity, RPCs, service-role lockout,
   quorum, expiry protection.
8. `20261128122000_rbac_audit_and_integrity_hardening.sql` — full audit coverage, append-only
   TRUNCATE guard, approval-limit structure, ticket helper, membership-oracle removal.
9. `20261128123000_rbac_cutover_remediation.sql` — repair migrated staff rows using the snapshot.
   Populate `public.user_roles_legacy.branch_id` and `mapped = true` for every legacy admin and
   technician **before** this step; it fails closed otherwise.

`20261028130000_require_aal2_for_roles.sql` is superseded: the RBAC access and hardening migrations
install the AAL2 rules and replace `user_roles`. Apply it before step 2 only if it was not already
applied; never apply it after step 5 because it targets the dropped `user_roles` table. See
`docs/RBAC_MIGRATION_PLAN.md` for dependencies and rollback.

Do **not** run these against production until:

- the CTO has approved the migration diff;
- a database backup exists;
- phone MFA works for the first staff accounts (staff reads require AAL2);
- the verification queries below have been run on staging.

Verification after applying (run as the SQL editor owner):

```sql
-- six roles, 50 permissions
select count(*) from public.roles;            -- 6
select count(*) from public.permissions;      -- 50
select count(*) from public.role_permissions; -- 50 (super_admin) + role sets

-- no direct client writes to assignments
select has_table_privilege('authenticated', 'public.user_role_assignments', 'insert'); -- false

-- the old table is gone but the rollback snapshot remains
select to_regclass('public.user_roles');           -- null
select count(*) from public.user_roles_legacy;     -- preserved

-- no silent global staff grants
select count(*) from public.user_role_assignments ura
join public.roles r on r.id = ura.role_id
where ura.branch_id is null
  and r.code in ('admin','technician','store_manager','finance_officer')
  and ura.revoked_at is null;                      -- 0 unless a Super Admin granted globally

-- no client/service-role write surface
select has_table_privilege('service_role', 'public.user_role_assignments', 'insert'); -- false
```

Bootstrap: see `docs/AUTH_SETUP.md` §4. Grant at least two global Super Admins.

## 10. Audit

`audit_logs` records actor, actor roles, actor type, AAL, action, resource, branch, before/after
JSON, reason, request id, IP/user agent, retention class and outcome. Triggers audit role
assignments, branches, roles, permissions, role-permission mappings, grant rules, conflict rules,
approval requests, approval limits, staff profiles and profile phone changes. Updates, deletes and
TRUNCATE are blocked by trigger, and clients have no write grant. The IP, user-agent and request id
come from PostgREST request headers; direct SQL writes may legitimately leave them NULL.

Retention policy: 7 years for `financial` records, at least 2 years for `security` events, subject
to legal review under Tanzania's Personal Data Protection Act 2022. Export to an external WORM/hash-
chained sink remains an open infrastructure item.

## 11. Open decisions

1. Refund approval amounts per role (required before `/finance` goes live).
2. Canonical branch list and whether stock is shared or per-branch (design assumes per-branch).
3. Whether an Admin may grant Store Manager/Technician, or all grants remain Super Admin only.
4. Whether high-risk combinations are flagged (current) or blocked outright.
5. AAL2 rollout: enable phone MFA before staff roles are granted.
6. Profile branch scoping: direct profile reads remain broad for `/admin/users`; use the masked
   `staff_customer_directory` for new surfaces and revisit when customer/order branch ownership is
   defined.
7. Refund/estimate amounts per role and currency (the table and checker exist; seed values are
   Founder/CTO input).
8. Actual RLS policies on `repairs`, `orders`, `inventory` and future `refunds` tables using the
   helpers above.
9. External audit sink and hash chain.

Security status after the corrective chain: **locally corrected and test-covered, but not
production-verified**. No migration has been applied to Supabase. See
`docs/RBAC_FIX_MAPPING.md`, `docs/RBAC_TESTING.md` and `docs/RBAC_RESIDUAL_RISKS.md`.
