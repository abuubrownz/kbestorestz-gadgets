# RBAC finding → fix mapping

Scope: independent CTO review of the `feat/rbac-foundation` work at `8b0f5b0`.
All changes listed here are **local files only**. No Supabase project was contacted and no
migration was applied.

Status values:

- **Corrected** — local SQL/doc/test change implemented and covered by a regression assertion.
- **Structural** — safe prerequisite implemented; full enforcement awaits business tables or data.
- **Unresolved** — not changed; risk retained for CTO/Founder decision.

| Finding | Severity | Issue | Correction | Files | Status | Test |
|---|---|---|---|---|---|---|
| RBAC-01 | Critical | Global customer assignment defeats branch isolation | `roles.scope` (`self/branch/global`); `has_permission` refuses `self` scope for branch predicates; `can_access_branch(permission, branch)` replaces untyped helper | `20261128120000_rbac_scope_hardening.sql`, `docs/RBAC.md` | Corrected | `rbac_security_regression.sql` §RBAC-01 |
| RBAC-02 | High | Sensitive role approval can be self-approved | Approval expiry (7 days), `decided_by <> requested_by/target_user_id`, `consumed_at`, decider must be active global Super Admin at AAL2, single-use consumption inside assignment RPC | `20261128121000_rbac_workflow_hardening.sql` | Corrected | §RBAC-02, §RBAC-17 |
| RBAC-03 | High | Legacy cutover globalises staff and drops source | Pre-cutover `user_roles_legacy` snapshot; remediation refuses to run while any legacy staff row is unmapped; global migrated rows revoked and replaced with branch-scoped grants | `20261109121500_rbac_legacy_backup.sql`, `20261128123000_rbac_cutover_remediation.sql` | Corrected | §RBAC-03, §RBAC-14 |
| RBAC-04 | High | Null-auth / service-role guard bypass | Null-actor writes rejected except customer signup and explicit transaction-scoped bootstrap; RPCs derive actor from `auth.uid()`; direct write grants revoked from `service_role` | `20261128121000_rbac_workflow_hardening.sql` | Corrected | §RBAC-04 |
| RBAC-05 | High | Branch-scoped Super Admin is effectively global | `super_admin.scope = global`; branch-scoped SA assignments rejected; `is_super_admin` requires global scope and NULL branch | `20261128120000_rbac_scope_hardening.sql`, `20261128121000_rbac_workflow_hardening.sql` | Corrected | §RBAC-05 |
| RBAC-06 | High | Audit gaps | Added `actor_type`, `actor_aal`, `retention_class`; unified `app.write_audit` captures IP, user agent, request id; coverage extended to all security tables, staff records and profile phone changes; TRUNCATE blocked; audit writes revoked from all client roles | `20261128122000_rbac_audit_and_integrity_hardening.sql` | Corrected | §RBAC-06 |
| RBAC-07 | High | Last Super Admin can be deleted/revoked concurrently | Advisory-lock-serialized quorum check; revocation and DELETE both guarded, including cascade deletes with no JWT; minimum two active global SAs | `20261128121000_rbac_workflow_hardening.sql` | Corrected | §RBAC-07 |
| RBAC-08/16 | High/Medium | Refund and estimate limits not enforced | `approval_limits` gains `branch_id`, exclusive target check, unique scope; `app.check_approval_limit` / `app.assert_approval_limit` fail closed on permission, AAL2 and branch | `20261128122000_rbac_audit_and_integrity_hardening.sql` | Structural | §RBAC-08/16 |
| RBAC-09 | High | Business-table RLS and assigned-ticket scope absent | `app.can_access_repair_ticket(branch, assigned_technician)` helper with AAL2, branch permission and assigned-ticket restriction | `20261128122000_rbac_audit_and_integrity_hardening.sql` | Structural | §RBAC-09 |
| RBAC-10 | Medium | AAL2 inconsistency | `app.is_aal2()` used by branch and security policies, helpers, all assignment RPCs and ticket/limit checks | `20261128120000_rbac_scope_hardening.sql`, `20261128121000_rbac_workflow_hardening.sql` | Corrected | §RBAC-10 |
| RBAC-11 | Medium | Expired/revoked assignment can be reactivated | Expiry is immutable on UPDATE; revoked rows cannot be reactivated; approvals cannot be reused after expiry | `20261128121000_rbac_workflow_hardening.sql` | Corrected | §RBAC-11 |
| RBAC-12 | Medium | Global profile PII reads | `staff_customer_directory` masked view: phone only for global Super Admin or global `customers.update`; branch staff see NULL; direct profile policy retained for `/admin/users` compatibility | `20261128120000_rbac_scope_hardening.sql` | Corrected for new surfaces; direct reads remain | §RBAC-12 |
| RBAC-13 | — | Not present in the CTO extract supplied with this task | No remediation claimed. Needs the original finding text before a fix or test can be written | `docs/RBAC_RESIDUAL_RISKS.md` | Unresolved — input needed | None |
| RBAC-14 | Medium | Transaction/rollback safety | Snapshot taken before cutover; no `DROP ... CASCADE`; new migrations are forward-only and documented with inverse steps; legacy table retained for restore | `20261109121500_rbac_legacy_backup.sql`, `docs/RBAC_MIGRATION_PLAN.md` | Corrected | §RBAC-14 |
| RBAC-15 | Medium | FK deletion failures / silent orphans | Approval-limit FKs use explicit RESTRICT; exclusive role/user target check; permissions and roles cannot be silently deleted while limits reference them | `20261128122000_rbac_audit_and_integrity_hardening.sql` | Corrected | §RBAC-15 |
| RBAC-17 | Medium | No secure assignment workflow | `app.request_role`, `app.decide_role_request`, `app.assign_role`, `app.revoke_role`, `app.set_role_permission`; AAL2, DB-derived actor, independent approval, single-use consumption | `20261128121000_rbac_workflow_hardening.sql` | Corrected | §RBAC-17 |
| RBAC-18 | Low | Role-membership oracle | `public.has_role(uuid, role)` revoked from `authenticated`; `app.has_own_role(code)` added for self checks; staff use scoped RLS | `20261128122000_rbac_audit_and_integrity_hardening.sql` | Corrected | §RBAC-18 |
| RBAC-19 | Low | Hardening/docs inconsistencies and unsafe helper | Untyped `app.can_access_branch(uuid)` dropped; docs reconciled with enforced behaviour; residual claims moved to the risk register | `20261128120000_rbac_scope_hardening.sql`, `docs/RBAC.md`, `docs/AUTH_SETUP.md`, this file | Corrected | §RBAC-18/19 |

## Priority summary

- **Priority 1 (01, 02, 03, 04, 05, 06, 07, 11):** corrected and test-covered.
- **Priority 2 (08/16, 09, 10, 12, 14/15, 17):** corrected or structurally prepared; 08/16 and 09
  remain structurally incomplete until business tables and seed amounts exist.
- **RBAC-13:** awaiting the original CTO finding text; deliberately left untouched.
