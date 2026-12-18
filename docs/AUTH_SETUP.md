# Switching on real accounts (sign-up, login, email and phone verification)

The website code is ready, but the **database must be prepared once** before staff roles and
profiles work. Sign-in itself works as soon as the Supabase project accepts email/password users;
until the first migration is applied, every account is treated as a **customer** and the profile
name falls back to the name supplied at registration.

## 1. Create the tables (once)

Apply the migrations in this order in Supabase **SQL Editor** → **New query**, one file at a time:

1. `supabase/migrations/20261028120000_auth_roles_profiles.sql` — profiles and the legacy role table.
2. `supabase/migrations/20261109120000_rbac_schema.sql` — branches, roles, permissions, assignments, approvals and audit.
3. `supabase/migrations/20261109121000_rbac_seed.sql` — the six approved roles, the permission catalogue and the role matrix.
4. `supabase/migrations/20261109121500_rbac_legacy_backup.sql` — snapshot `user_roles` before the cutover.
5. `supabase/migrations/20261109122000_rbac_access.sql` — base helper functions, RLS, audit triggers, the role-assignment guard and the cutover to `user_role_assignments`.
6. `supabase/migrations/20261128120000_rbac_scope_hardening.sql` — explicit role scope, AAL2 consistency, masked customer directory.
7. `supabase/migrations/20261128121000_rbac_workflow_hardening.sql` — approval integrity, secure RPCs, service-role write lockout, Super Admin quorum.
8. `supabase/migrations/20261128122000_rbac_audit_and_integrity_hardening.sql` — full audit coverage, approval-limit structure, ticket helper, membership-oracle removal.
9. `supabase/migrations/20261128123000_rbac_cutover_remediation.sql` — repair migrated staff rows from the snapshot. **Before this step**, populate `public.user_roles_legacy.branch_id` and `mapped = true` for every legacy `admin`/`technician` row.

The RBAC access migration **replaces `public.user_roles`** with `user_role_assignments`. The older `20261028130000_require_aal2_for_roles.sql` is **superseded**: apply it before step 2 only if it has not already been applied; never apply it after step 5 because it targets the dropped `user_roles` table. `docs/RBAC_MIGRATION_PLAN.md` has the full dependency and rollback plan.

`docs/RBAC.md` is the design of record: roles, permission matrix, branch model and the bootstrap SQL for the first Super Admin.

**Order matters for the second factor:** staff-wide reads require AAL2. Finish section 3 (working phone MFA) before granting staff roles, or the staff member will see the interface shell but no data.


## 2. Turn on email confirmation

Supabase dashboard, **Authentication**:

- **Sign In / Providers**, then **Email**: keep **Confirm email** switched **on**. Set the minimum
  password length to **8**.
- **URL Configuration**:
  - **Site URL**: your live address (for example `https://kbestorestz.lovable.app`, or your own
    domain once connected).
  - **Redirect URLs**: add `https://<your live address>/login` and
    `https://<your live address>/reset-password`. While testing, you may also add your preview
    address.
- **SMTP Settings**: Supabase's built-in email is for testing only and is heavily limited. Before
  real customers register, set up a real sender (a service such as Resend, Brevo or Zoho) so
  confirmation emails arrive reliably and do not land in spam.

### Optional: Facebook sign-in

The login page shows **Continue with Facebook** only when the project reports the Facebook
provider as enabled, so the button never dead-ends. To switch it on:

1. In **Meta for Developers**, create an app and add the **Facebook Login** product.
2. Add `https://<project-ref>.supabase.co/auth/v1/callback` to the Facebook Login **Valid OAuth
   Redirect URIs**.
3. In Supabase **Authentication → Sign In / Providers → Facebook**, enable the provider and paste
   the Meta app ID and secret.
4. Add `https://<site>/login` (and `http://localhost:8080/login` while testing) to the Supabase
   redirect URLs.

Facebook is the only social provider supported natively here. Instagram would need a custom Meta
OAuth backend, Telegram would need a custom Login Widget plus a signed Edge Function, and WhatsApp
is a messaging channel rather than an identity provider, so “sign in with WhatsApp” is not possible.

Social accounts do not supply a Tanzanian phone number, so they skip phone MFA and sign in with the
provider plus email. A phone can be added later as an account step.

## 3. Configure SMS phone verification

The app asks for a phone MFA code after every password sign-in **once the account has a verified
phone factor**. On a user's first sign-in it enrols the Tanzanian mobile number supplied during
registration and asks the user to verify it. Later sign-ins send a fresh code to that verified
number. Supabase creates and verifies the OTP; the application does not store or handle the
plaintext OTP.

SMS delivery uses Supabase Auth's signed **Send SMS Hook** and an Edge Function adapter for
Africa's Talking. This repository does not contain provider credentials, an approved sender ID,
or proof that live SMS delivery is enabled.

1. In Africa's Talking, create/confirm the SMS account and obtain the API key and username.
   Confirm Tanzania coverage, production status, account balance/pricing, and sender-ID approval
   with the provider. Keep all secrets out of Git and chat.
2. In Supabase **Authentication → Multi-Factor Authentication**, enable phone factors for the
   project. Keep email/password as the first factor.
3. Deploy `supabase/functions/send-sms-hook` to the intended Supabase project using an
   authenticated Supabase CLI environment. The function has JWT verification disabled because
   it validates Supabase Auth's signed webhook request itself.
4. Configure these **Edge Function secrets** using the Supabase Dashboard's function secrets
   interface or an approved secret manager:
   - `SEND_SMS_HOOK_SECRET`: the signing secret created for the Supabase Send SMS Hook.
   - `AFRICASTALKING_API_KEY`
   - `AFRICASTALKING_USERNAME` (`sandbox` for provider sandbox, or the approved production name).
   - `AFRICASTALKING_SENDER_ID` only if a sender ID has been approved; otherwise omit it.
5. In Supabase **Authentication → Hooks**, configure the **Send SMS Hook** to call this Edge
   Function with its matching signing secret. Configure provider and Auth rate limits before
   enabling for customers.
6. Test first with a provider-approved test number/account. Confirm delivery and failure behavior
   before production use. Provider credentials and live SMS delivery are not configured by this
   repository change.

If a **verified** phone factor exists but the challenge cannot start, sign-in fails closed: the
account does not reach its customer, technician, or admin area. That is deliberate, so a working
second factor cannot be bypassed by breaking the challenge.

If the account has **no verified phone factor yet** and enrolment cannot start — the project's
phone provider is off, the SMS hook is missing or the number is absent — the app logs a warning and
signs the user in with email and password only (AAL1). This prevents a total lockout while the
Supabase project is still being configured, and it is reported in the browser console. As soon as
phone verification is configured, the next sign-in enrols the number and later sign-ins require the
code. Do not treat the fallback as the production security model.

There is no self-service phone replacement or recovery flow in this milestone. Define and test an
account-recovery procedure before production so customers who lose access to their verified phone
are not permanently locked out.

### When the sign-up SMS is actually sent

The sign-up form collects the phone number and stores it on the account, but **Supabase cannot send
a phone OTP for an email + password sign-up before the email is confirmed.** The confirmation link
creates the first session, and that is what allows the app to enrol the phone factor and request the
code. So the real sequence is:

1. Customer registers with name, phone, email and password.
2. Supabase emails a confirmation link.
3. The customer opens the link. The app receives a signed-in session, enrols the phone number from
   step 1, and the SMS hook sends the six-digit code.
4. The customer enters the code and only then reaches the account.

If the email link is never opened, no SMS is sent. If the project ever switches **Confirm email**
off, the code is sent immediately after registration instead — do not make that change without CTO
approval, because it weakens the account-recovery guarantee.

**Forgot password** is email-only in Supabase. The sign-in and registration panels now open a
dedicated reset view that sends a one-time email link to `/reset-password`; it never claims to send
an SMS reset. Customers without access to the registered email are pointed at support for manual
verification.

### Free ways to test the OTP before paying for SMS

- **Supabase test phone numbers** (Authentication → Phone provider → test numbers): add a number and
  a fixed code. Supabase accepts that code without calling the SMS hook, so end-to-end testing costs
  nothing. Never use these numbers for real customers.
- **Africa's Talking sandbox**: free sandbox messages to numbers you have verified in the sandbox;
  useful for checking the hook adapter itself.
- Production SMS is not free. Budget for one message per new account and one per sign-in.

### Choosing a bulk SMS provider for Tanzania

Prices below are published list prices found on the providers' public coverage pages; confirm the
current quote and sender-ID approval before budgeting.

| Provider | Tanzania outbound SMS | Notes |
| --- | --- | --- |
| **Beem Africa** | **TZS 20** (1–10,000), TZS 18 (10k–25k), TZS 17 (25k–50k), TZS 16 (50k–100k), TZS 14 (100k–250k), TZS 13 (250k–500k), TZS 12 (500k–1M) | Tanzania-based; sender ID registration required. Cheapest published local rate found. |
| **Africa's Talking** | Confirm current Tanzania quote | Already wired into `send-sms-hook`; free sandbox for testing. Keep as the low-effort path. |
| **Twilio** | **USD 0.4336** per segment (Oct 2026) | About 50–60× the Beem rate; only sensible if global coverage matters more than cost. |

**Recommendation:** use **Beem Africa for production volume** and keep the existing Africa's Talking
adapter as the fallback/testing route. Switching providers is a small change to
`supabase/functions/send-sms-hook/index.ts` (add a `SMS_PROVIDER` branch, keep the same signed-webhook
validation and `+255[67]` guard), followed by new Edge Function secrets and a sender-ID approval.
That is an infrastructure change: get CTO approval, then test with one number before enabling it for
customers. For a zero-cost pilot, use Supabase test phone numbers and the Africa's Talking sandbox.
WhatsApp authentication templates are a possible cheaper fallback later (Beem lists about
USD 0.01 per authentication message for the rest of Africa), but they need a WhatsApp Business
account and approved templates.

## 4. Make yourself the first administrator

1. Go to the website, open **Sign in**, then **Create account**, and register with your own email.
2. Click the link in the confirmation email.
3. In Supabase **SQL Editor**, create your branch if the project has none yet:

   ```sql
   insert into public.branches (code, name, address, phone)
   values ('dar-es-salaam', 'Dar es Salaam', 'Your address', '+255700000000')
   on conflict (code) do nothing;
   ```

4. Grant the **Super Admin** role globally. Change the email to yours. The guard rejects
   null-actor writes unless an operator explicitly opens a transaction-scoped bootstrap window:

   ```sql
   begin;
   select set_config('app.rbac_bootstrap', 'on', true);

   insert into public.user_role_assignments (user_id, role_id, branch_id, reason)
   select u.id, r.id, null, 'Bootstrap owner account'
   from auth.users u
   join public.roles r on r.code = 'super_admin'
   where u.email = 'your-email@example.com'
   on conflict do nothing;

   commit;
   ```

5. Grant a **second** Super Admin the same way. At least two active global Super Admins must remain;
   the database rejects the revocation or deletion that would leave fewer than two.
6. Sign out and sign in again. You will now see the Admin dashboard link.

`branch_id = null` means **global**. Only a Super Admin may hold or create a global assignment.
Granting `admin`, `finance_officer` or `super_admin` through the app requires an approved
`role_assignment_requests` row; direct SQL from the Supabase editor is the bootstrap path.

### The users & roles directory

`/admin/users` (Admin console → **Users & roles**) lists every real account with name, phone,
active roles and joined date, and filters by all six roles. It reads `profiles`,
`user_role_assignments` and `roles`, so it shows a setup card until §1 has been applied. Staff-wide
reads require a verified second factor (AAL2). Email addresses live in Supabase's protected `auth`
schema and are deliberately not exposed to the browser; add an admin-only RPC later if the team
needs them.

## 5. Adding branch staff

Ask the technician, store manager or finance officer to register on the website and confirm their
email. Then run the grant with their branch:

```sql
begin;
select set_config('app.rbac_bootstrap', 'on', true);

insert into public.user_role_assignments (user_id, role_id, branch_id, reason)
select u.id, r.id, b.id, 'Initial staff grant'
from auth.users u
join public.roles r on r.code = 'technician'   -- or store_manager, finance_officer
join public.branches b on b.code = 'dar-es-salaam'
where u.email = 'staff@example.com'
on conflict do nothing;

commit;
```

After bootstrap, use the secure RPC workflow instead of direct SQL: `app.request_role(...)`,
`app.decide_role_request(...)` (global Super Admin only), `app.assign_role(...)` and
`app.revoke_role(...)`. Approvals are independent, expire after 7 days and are single-use.

Nobody can give themselves staff access from the website. A staff member keeps the **customer**
baseline role, so they can still use their own account, orders and repairs. Multiple roles are
additive; a technician may also be a store manager, with each role scoped to its branch.

## What this does and does not protect

- Registering always creates a **customer**. Role assignments live in their own table that
  customers cannot change, and a user cannot assign a role to themselves.
- The admin and technician pages hide themselves from other roles, but the **real protection of
  data is the database security rules**. Staff-wide reads require Supabase AAL2 (verified phone
  MFA). Route guards are a user-experience layer only.
- Every future business table must also have its own least-privilege RLS policies, scoped by
  `branch_id` where the data is branch-specific.
- Dashboard business data is still sample data; phone MFA does not make sample business records
  persistent or turn them into customer-specific records.
- Customers' names, phone numbers and emails are personal data. Before launch, confirm your
  privacy notice and data handling with a Tanzanian lawyer (Personal Data Protection Act, 2022).

## Troubleshooting sign-in

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| “Email or password is incorrect” for an account that was just created | The email address has not been confirmed, or the password is genuinely wrong | Open the confirmation link, or use **Send the email again** on the sign-in screen |
| No confirmation or reset email arrives | Supabase's built-in email is rate-limited and often filtered | Configure **Authentication → SMTP Settings** with a real sender before testing with customers |
| The email link opens the live site (or an error) instead of `localhost:8080` | `http://localhost:8080/login` and `http://localhost:8080/reset-password` are not in **Redirect URLs** | Add both (plus `http://localhost:8080/**` while developing) under **Authentication → URL Configuration** |
| Sign-in succeeds but no SMS arrives and no code screen appears | Phone provider is disabled on the project | The app signs the user in with email/password only (see §3); enable phone MFA when ready |
| Signed in, but there is no Admin/Technician link | The RBAC migration is not applied, the role has not been granted, or staff reads are blocked without AAL2 | Run §1, grant the role in §4–5, and finish §3 before granting staff roles |
| “Continue with Facebook” is missing | Facebook is not enabled on the Supabase project | The button is hidden by design until §2 (Facebook) is configured |
| Facebook returns to the site with an error | The Meta callback or Supabase redirect URL is wrong | Recheck the callback and redirect URLs in §2 |
| `/admin/users` shows a setup card | `profiles`, `roles` or `user_role_assignments` is missing | Apply the full nine-migration chain in §1, then reload |
| `/admin/users` loads but lists no roles | Staff reads need AAL2, or the role grant is missing | Finish phone MFA (§3), then check `user_role_assignments` for an active row |
| “Too many attempts or emails sent” | Supabase Auth rate limit, including email sends | Wait a few minutes; for repeated testing use test phone numbers (§3) and a real SMTP sender |

## Testing checklist

- Register a new account: you should see "Check your email" with a three-step notice that shows
  the phone number masked, and **cannot** reach the account until you click the link.
- Open the confirmation link. With phone verification configured, you land on **Verify your phone
  number** and the SMS hook requests a code for the number entered at sign-up. If it does not
  arrive, **Send a new code** is disabled for 45 seconds and then works. With no phone provider or
  SMS route configured, you are signed in with email and password only.
- After the code (or the password-only fallback) you land on **My account**; `/admin` shows "You
  don't have access" for a customer.
- Sign out and sign in again: when a verified phone factor exists, another SMS code is required
  before the account loads.
- **Forgot your password?** opens the reset view from both the sign-in and registration panels. A
  valid email sends a link that opens **Choose a new password**; the same neutral confirmation shows
  for an address with no account.
- A wrong password shows one neutral message.
- With only an AAL1 session, direct reads/writes of `user_role_assignments` must be denied by RLS
  except for the user's own rows.
