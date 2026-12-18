# RBAC security test guide

## What exists

`supabase/tests/rbac_security_regression.sql` is a dependency-free SQL suite. It creates temporary
auth users, branches and assignments, exercises negative and positive cases, and ends with
`rollback`. It needs no npm test runner and adds no package dependencies.

`supabase/tests/org_branch_foundation.sql` is a second staging-only suite for organization
ownership, branch-scoped employee placement and the transfer-approval workflow. It also rolls back.

## Critical warning

Run it **only on a throwaway staging clone** of the Supabase database, using the project-owner /
migration role. It writes to `auth.users`, changes role assignments and inserts audit rows. The
file rolls back its transaction, but a clone is still the only safe target. Never point it at
production.

## How to run

With an authenticated Supabase CLI session:

```bash
supabase db reset --linked   # ONLY against the disposable staging project
psql "$STAGING_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/rbac_security_regression.sql
psql "$STAGING_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/org_branch_foundation.sql
```

Or paste the file into the staging project's SQL Editor as one query. A passing run ends with
`ROLLBACK` and no assertion errors. Any `ASSERTION FAILED` message is a release blocker.

## Coverage

| Section | Finding |
|---|---|
| `RBAC-01` | Customer self-scope cannot satisfy branch predicate |
| `RBAC-02` | Self-approval rejected; expiry column present |
| `RBAC-03` | No uncorrected global migrated staff assignment |
| `RBAC-04` | Null-auth write and service-role direct write rejected |
| `RBAC-05` | Branch-scoped Super Admin rejected; global scope enforced |
| `RBAC-06` | Audit context columns, request coverage, TRUNCATE blocked |
| `RBAC-07` | Second-to-last Super Admin revocation/deletion rejected |
| `RBAC-08/16` | In-limit passes, over-limit fails, branch-specific limit isolated |
| `RBAC-09` | Assigned ticket allowed, unassigned and AAL1 denied |
| `RBAC-10` | AAL1 branch access denied, AAL2 allowed |
| `RBAC-11` | Expiry change and revoked-row reactivation rejected |
| `RBAC-12` | Masked phone for branch staff, visible to global Super Admin |
| `RBAC-14` | Legacy rollback snapshot structure retained |
| `RBAC-15` | Referenced role cannot be deleted while a limit exists |
| `RBAC-17` | Request → decide → assign → single-use consumption |
| `RBAC-18/19` | Membership oracle and unsafe helper signature removed |

RBAC-13 has no test because the original finding text was not included in the supplied CTO extract.
It is recorded in `docs/RBAC_RESIDUAL_RISKS.md`.

## Manual checks that SQL cannot prove here

- Phone MFA challenge and AAL2 JWT claim on a real staff account (`external.phone=false` blocks this
  in the current environment).
- PostgREST header-derived IP/user-agent/request-id values; direct SQL may leave them NULL.
- Browser UI behaviour: `/admin/users`, `/account`, checkout and route guards after roles change.
- That no service-role key exists in the repository or client bundle.
- Deployment configuration and external provider secrets.

## Local static checks already run on the reviewed baseline

```bash
bun x tsc --noEmit
bun run build
```

These validate the application code, **not** SQL execution. The corrective SQL has not been applied
or executed against any database in this environment.
