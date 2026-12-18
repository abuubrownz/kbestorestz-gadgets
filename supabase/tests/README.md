# Supabase tests

- `rbac_security_regression.sql` — staging-only SQL assertion suite for the RBAC CTO findings.
  See `docs/RBAC_TESTING.md` for how to run it and the safety warnings.
- `org_branch_foundation.sql` — staging-only SQL assertion suite for organizations, branch-scoped
  employee assignments and the transfer-approval workflow. Run after the full migration chain.

There is no JavaScript test runner in this repository. Do not add one for this work.
