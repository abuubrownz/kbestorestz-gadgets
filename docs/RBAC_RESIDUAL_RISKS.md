# RBAC residual risks and unresolved inputs

No migration has been applied and no live Supabase project was contacted. The items below remain
open after the local corrective chain.

## Production blockers

1. **CTO sign-off is required** for the complete nine-migration chain. The original three RBAC
   migrations are still vulnerable if applied without steps 4 and 6–9.
2. **Database backup and tested restore** are required before any apply operation.
3. **Working phone MFA** is unavailable (`external.phone=false`). Staff reads and every role change
   require AAL2; verification cannot be completed until a provider, hook and at least two staff
   factors work. Customers currently have an AAL1 fallback by design; this is not the production
   security model.
4. **Two global Super Admins** must be bootstrapped using the transaction-scoped
   `app.rbac_bootstrap='on'` window. The database enforces the minimum but cannot create them.
5. **Transaction-scoped bootstrap is an operator privilege.** Any party able to run SQL as the
   project owner can set it. Keep owner credentials out of application code and CI.

## Structurally prepared, not fully enforced

6. **RBAC-08/16 refund and estimate limits:** `approval_limits` and the fail-closed checker exist,
   but no refund/estimate tables or per-role amounts exist. The actual write path must call
   `app.assert_approval_limit` and enforce requester ≠ approver. Amounts are a Founder/CTO input.
7. **RBAC-09 business-table RLS:** `app.can_access_repair_ticket` exists, but `repairs`, `orders`,
   `inventory` and future `refunds` tables need their own RLS policies using the helper. Assigned
   technician data is not yet present in this repository.
8. **RBAC-12 direct profile reads:** the masked view is safe for new surfaces, but `/admin/users`
   still reads `profiles` directly for compatibility. Full branch-scoped profile privacy needs a
   customer→branch ownership source (for example `customer_branch_links` derived from orders).
9. **External audit sink:** database audit rows are append-only within Postgres and classify
   retention, but there is no WORM/hash-chained export or tamper-evidence outside the database.
10. **Cross-branch audit naming:** the design promises an audit record naming both branches. The
    helper layer exists; a future inventory-transfer RPC must emit both branch ids.

## Input still needed

11. **RBAC-13:** the supplied CTO review extract did not include the finding text. No fix or test
    was invented for it. Please re-share that finding before sign-off.
12. Canonical branch list and seed data. The cutover remediation refuses to run while legacy
    admin/technician rows are unmapped in `public.user_roles_legacy`.
13. Refund approval amounts, currencies and whether limits are role-based, user-based or both.

## Environment gaps outside this task

14. Custom SMTP, SMS provider and sender ID, Edge Function secrets, Meta app, and Vercel deployment
    configuration remain unconfigured.
15. `feat/real-auth` is behind `origin/main` by four brand/contact commits; no merge was performed.

## Verification limitation

The SQL regression suite has been written but not executed here because no database was connected.
`bun x tsc --noEmit` and `bun run build` validate application code only. All runtime claims remain
provisional until the suite passes on a staging clone.
