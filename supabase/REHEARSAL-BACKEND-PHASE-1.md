# Backend Phase 1 — branch rehearsal plan

**Status: PLAN ONLY. Nothing in this document has been run.** No SQL has been applied to any database, no Edge Function
has been deployed, no scratch project exists. Every step marked **[GATE]** needs your explicit approval first.

**Rehearsal package prepared 2026-09-25 (§0a) — every file in it is unexecuted.** The exact actions that need your approval, one by one, are in §0b.
No scratch project, restore, migration, deployment, secret, test user or browser session has been created or run.

What is rehearsed, in this order:

| # | Migration | Rollback | Purpose |
|---|---|---|---|
| 1 | `20260930230000_auth_uuid_identity_core.sql` | `rollbacks/…230000…_rollback.sql` | Auth UUID becomes the authoritative identity; legacy `user_id` stays NOT NULL and dual-written |
| 2 | `20260930240000_credential_reset_authorization.sql` | `rollbacks/…240000…_rollback.sql` | `admin.fn_can_reset_user_credentials(bigint)` |
| 3 | `20260930250000_onboarding_and_employee_provisioning.sql` | `rollbacks/…250000…_rollback.sql` | `fn_complete_organization_setup`, `fn_provision_employee`, request provisioning (Auth user first), DTS_CORE_ADMIN wiring |
| 4 | `20260930260000_wfo_work_location_reference.sql` | `rollbacks/…260000…_rollback.sql` | `wfo_employee.work_location_id` (FK to `admin.organization_location`), its same-organization/active trigger, `wfo.fn_work_locations()` (the only read path Workforce gets), `fn_create_employee_record` writes the new column and **no longer writes or accepts the legacy `work_location` text**; the same trigger makes that column read-only (clear-only) for every writer. Authored 2026-09-25; **not yet rehearsed, syntax-checked with `pglast` only** |
| 5 | `20260930270000_employee_login_atomicity_and_provenance.sql` | `rollbacks/…270000…_rollback.sql` | **G1** the creator's password is set at `createUser` and its authority (`fn_can_reset_user_credentials`) is decided *inside* the transaction, so a create is all-or-nothing; **G2** `wfo.fn_assert_login_provenance` — mode `new` accepts only an Auth user the Edge Function stamped for this caller and request, minted within 5 minutes, not yet an employee; **G3** `fn_provision_employee` mode `add` (Add Login to an existing employee); `wfo.fn_can_provision_employee_login()` (pre-flight **and** version marker). Authored 2026-09-26; **never executed, syntax-checked with `pglast` only** |

…and, only on the scratch project, the SIX Edge Functions `onboard-organization`, `provision-employee` (new),
`provision-app-user`, `create-app-user`, `set-user-password`, `change-own-password` (new).

**Exact order, scratch only, as of 2026-09-26 (superseding the line above — §0e is now the single, current, executable runbook):**
`225000` → `230000` → `240000` → `250000` → `260000` → `270000` → `280000` → `290000` → `300000` → `305000` → `310000` → `320000` (each with its post-conditions), then the SQL suites, the six Edge
Functions, and the flows in §0e. `330000` (the employee-photo proposal) is **not** in this sequence — it is proposal-only, not a file in `migrations/`. Nothing is applied or deployed to production until the round-trip rollback and re-apply pass.

## 0a. The rehearsal package (prepared, **unexecuted**)

| Item | Used at | What it is | State |
|---|---|---|---|
| `supabase/migrations/20260930{230000,240000,250000,260000,270000}_*.sql` | R4, R5, R5b, R5c | The five migrations, in this order | unapplied; `260000` revised 2026-09-25 (retires the legacy location text); `270000` authored 2026-09-26 |
| `supabase/rollbacks/…{270000,260000,250000,240000,230000}…_rollback.sql` | R10 | Matching rollbacks, each md5-guarded | unexecuted; `260000`'s guard checksum regenerated; `270000`'s restores the `250000` `fn_provision_employee` body verbatim (md5 `ae89b5f8…`) |
| `supabase/tests/rehearsal_baseline_md5_check.sql` | R3, R10 | 25 live functions still match the rollback pre-images | unexecuted here (the equivalent SELECT was run read-only on live: 25/25) |
| `supabase/tests/onboarding_provisioning_test.sql` | R7 | 86 behaviour checks for 230000–250000. **Run again after 260000 and 270000 are applied:** it creates employees with no location (a failure is a 260000 regression) and, since 270000, mints every `new`-mode login with `pg_temp.mkuser_for()` — the provenance stamp the Edge Function writes | never executed; updated 2026-09-26 for 270000 |
| `supabase/tests/employee_login_atomicity_270000_test.sql` | **R7c** | **46 checks** for 270000: catalog + ACLs + no numeric payload key (6), G1 create with grants and audit (7), G1 rollback at each failure point — pre-check, employee step, credential gate (5), G2 provenance refused in seven variants (8), G3 Add Login incl. same-employee / no-duplicate / other-organization / terminated / credential gate (13), duplicate + isolation (3), fixtures (4) | never executed; `REHEARSAL:` marks its guesses |
| `supabase/tests/work_location_260000_test.sql` | **R7b** | **33 checks** for 260000: catalog (10), create path (8), update path (11), RESTRICT (1), `fn_work_locations` fails closed (3). Positive `fn_work_locations` path is flow F6c | never executed; `REHEARSAL:` marks its guesses |
| `supabase/rehearsal/scratch-guard.mjs` (+ `.test.mjs`, 10 tests) | every script | Refuses live, SSN, a key from another project, and any run without a per-run approval — before any network call | tested; **also run aimed at live and SSN: refused, exit 2** |
| `supabase/rehearsal/verify_app_metadata_merge.mjs` | **R8b** | Proves the Auth admin update **merges** `app_metadata` (does not overwrite `provider`/`providers` or unrelated keys), using the exact payloads the setters send; also that a user cannot clear the flag themself. **Step 6 (2026-09-26)** proves the single `createUser` call `provision-employee` now makes — password + `must_change_password` + a nested `provisioning` stamp — is accepted, the stamp is stored intact, the user signs in at once, and a user cannot forge the stamp | syntax-checked; never executed |
| `supabase/rehearsal/BROWSER-VALIDATION-CHECKLIST.md` | **R9b** | Manual: dark mode, forced-password-change redirection, employee create/edit, organization switching, empty-location behaviour, and (§6, foundation) the hook from the browser, My Profile, Access and Roles, active-organization isolation (6 sections, ~75 rows) | not run |
| `supabase/functions/{onboard-organization,provision-employee,provision-app-user,create-app-user,set-user-password,change-own-password}` | R8 | The SIX functions to deploy to scratch | undeployed; unit tests pass |
| `docs/WFO-EMPLOYEE-PHOTO-PROPOSAL.md` (`330000`, future) | — | **Not part of this rehearsal.** A reviewed proposal only; not in `migrations/`. It was `270000`, then `280000`, then `310000`, until those numbers were used by the login-atomicity, password-change-guard and administrator-backfill migrations | proposal |

## 0b. Actions that need your explicit approval (nothing below has been done)

Approve each line, or approve the whole list; **until then none of it happens.**

| # | Action | Cost / risk | What I need from you |
|---|---|---|---|
| A1 | **Create the scratch project** `druthionone-rehearsal-<date>` (a restore of a live backup into a *new* project, Supabase dashboard → Backups → *Restore to new project*) | Paid project for the rehearsal's duration. Reads live only via Supabase's own backup. | Your go-ahead; you (or I, if you prefer) click restore. I will not touch live. |
| A2 | **Restore / copy data** — only if a backup cannot be restored to a new project: `pg_dump` from live, `psql` into scratch | Reads live (read-only). I have no live connection string and should not get one. | **You** run the dump. |
| A3 | **Create the marker schema** `zz_rehearsal_marker` on scratch (the wrong-database guard, §2) | None (scratch only) | The scratch ref, so I can set `REH_DB_URL` for scratch alone. |
| A4 | **Apply the five migrations** to scratch, in order: `230000 → 240000 → 250000 → 260000 → 270000` (R4, R5, R5b, R5c) | Scratch only; each has post-conditions | — |
| A5 | **Run the SQL suites** on scratch: baseline check (R3), the 86 checks (R7), the 33 checks (R7b), the 46 checks (R7c) — all roll back their own rows | Scratch only | — |
| A6 | **Deploy the six Edge Functions to scratch only** and **set their secrets on scratch** (`SITE_URL`, `INVITATION_FROM_EMAIL`, `SUPPORT_EMAIL`, and whichever email-provider key the invitation function uses) (R8) | Scratch only; `verify_jwt` = true. Production deploy is a *separate, later* approval. | The scratch email settings; **the scratch service-role and anon keys supplied as environment variables in your terminal, not pasted into chat.** |
| A7 | **Run the merge check** `verify_app_metadata_merge.mjs` (R8b): creates and deletes **two throwaway Auth users** on scratch (one for the merge checks, one for the atomic-mint step 6) | Uses the scratch service-role key; the guard refuses anything but scratch | The keys, as in A6, and `REHEARSAL_APPROVED=yes-scratch-only` typed by you for the run. |
| A8 | **Seed the R9 users** (platform admin, Organizations A and B, HR users, employees, a location in B) and **run flows F1–F11, F1d, F6c–F6i** | Writes real rows to scratch | — |
| A9 | **Manual browser validation** (R9b): a local dev server pointed at scratch, driven by you or, if you approve, by me through the Chrome extension | A local build with scratch's URL + anon key in `.env`. **I will not claim any browser result I did not observe.** | Approval for me to drive a browser, or you run it. |
| A10 | **Rollback round trip and re-apply** (R10, R11) on scratch — including the check that the deployed `provision-employee` **fails closed** once `270000` is rolled back | Scratch only | — |
| A11 | **Teardown** — delete the scratch project (R12) | Stops the cost | Your explicit go-ahead. |

**A4, A5, A8 and A10 as written cover only the first five migrations.** §0d adds `280000`, `290000` and `300000`, three SQL suites, the real-HTTP proof of the hook (R5d-http) and the foundation flows (R9c); each needs its own explicit approval.

Nothing touches DruthionOne (`ftvphmlllttgtpmmgzvp`) except the read-only backup in A1/A2, and nothing ever touches SSN (`jyfzglsougbnqvpansps`).

## 0c. Known unexplained events (recorded, not explained)

| # | Event | What is known | What is not | Status |
|---|---|---|---|---|
| U1 | **Edge Function suite (`npx vitest run supabase/functions`) failed once** on 2026-09-25 while validating the forced-password-change work | Summary line only: `Test Files 1 failed \| 5 passed (6)`, `Tests 1 failed \| 84 passed (85)`. The five files that printed `✓` were `change-own-password`, `create-app-user`, `set-user-password`, `provision-app-user`, `onboard-organization`; the suite has six files, so **by elimination the failing file is `provision-employee/index.test.ts`** (19 tests). The failing test name, assertion and stack were **not captured** — the output was filtered and not saved. | **Which test, and why.** | **Unexplained / flaky.** Not to be described as a clean pass. |
| — | Reproduction attempts | **14 consecutive full runs of the Edge suite green (85/85)**, 8 of them while a full `vitest run` ran concurrently to load the CPU; 3 solo runs of `provision-employee` green (19/19); the concurrently-loaded full run showed only the 4 known non-Edge failures. | Nothing reproduced it. | Open. |
| — | Hypothesis (**not confirmed**) | `vitest.config.ts` already records load-induced timeouts from a previous growth of the suite (thread cap, and `testTimeout` raised to 10 s). The Edge tests `vi.resetModules()` and dynamically `import('./index')` in every test, which is slower under load. A timeout under load fits, but nothing observed proves it. | — | If it recurs, capture it (below) before theorizing. |

**How to capture it next time:** `npx vitest run supabase/functions --reporter=verbose 2>&1 | tee edge-run-$(date +%s).log` (verbose, saved, unfiltered), or `--reporter=json --outputFile=edge.json`. A run that fails, then passes on rerun, is the event; keep the failing log. Do not add retries to hide it.

---

## 0d. Foundation addendum — migrations 280000, 290000, 300000 (added 2026-09-26; **not yet rehearsed, not applied anywhere**)

Three more migrations follow `270000`, each with a paired, md5-guarded rollback and its own SQL suite. **Numbering:** `270000` login atomicity/provenance ·
`280000` server-enforced password-change guard · `290000` active-organization RLS · `300000` employee + My Profile foundation. The employee-photo proposal
is **`330000`** (not built). The test IDs are defined in [`docs/WFO-FOUNDATION-TEST-MATRIX.md`](../docs/WFO-FOUNDATION-TEST-MATRIX.md) — reconcile them against the original checklist.

| Item | Used at | What it is |
|---|---|---|
| `migrations/20260930{280000,290000,300000}_*.sql` + `rollbacks/…_rollback.sql` | R5d, R5e, R5f, R10 | **280000** three layers: PostgREST pre-request hook (`ALTER ROLE authenticator SET pgrst.db_pre_request` — a **platform setting**; the migration WARNs and continues if it may not set it), a RESTRICTIVE `must_change_password_guard` policy on every RLS-enabled table in `admin`/`wfo`/`mfin` and on `storage.objects`, and the RBAC engine (`fn_effective_interface_privileges`, `fn_caller_organization_id`, `fn_switch_organization/application`). **290000** a RESTRICTIVE `active_organization_only` policy on every RLS-enabled `wfo` table with an `organization_id`. **300000** `admin.role.org_assignable`, the role picker, idempotent create, employee access, My Profile read model and allow-listed writes, and the rebuilt `fn_provision_employee` / `fn_my_profile_summary`. Every replaced function is md5-guarded against its **actual** predecessor (230000 / 250000 / 270000 / 110100 — verified by script 2026-09-26, and each rollback restores it byte-for-byte). |
| `tests/foundation_auth_guard_280000_test.sql` | **R7d** | 51 checks: catalog + hook configured (`1.3`), AUTH-01..06, LOGIN-07, and an INFO list of routines the hook alone covers (`6.1`) |
| `tests/foundation_org_scope_290000_test.sql` | **R7e** | 31 checks: ORG-01..06, ORG-10 (a person who is an administrator of BOTH A and B, active in A) |
| `tests/foundation_employee_profile_300000_test.sql` | **R7f** | 107 checks: EMP-01..10, PROV-01/04..07/09/12, PROF-01..09, ORG-07 |
| `functions/_shared/session-guard.ts` (+ test) | R8 | The Edge boundary of the guard: 403 before any service-role client exists, in six functions |

**What was read from live (read-only catalog queries against DruthionOne, 2026-09-26) and what it changed.** The `wfo_employee_contact` / `_address` CHECK constraints are
**uppercase** (`PHONE`, usage `MOBILE|HOME|OTHER` — `PERSONAL` only for `EMAIL`; `HOME`) and `wfo_employee_address.country_id` is `NOT NULL`. The first draft of `300000` (and the older
`wfo.fn_hire_employee`, **not changed**) wrote lowercase `phone`/`personal`/`home` with no country — every such insert would have failed. `300000` and its suite now follow the live vocabulary.
Live today: `admin` 35 / `wfo` 23 / `mfin` 41 tables, **all with RLS on** (so the guard's table layer reaches every one), `app_audit` 7 tables (RLS on, **not** in the guard's schema list and **not** exposed through the Data API: `pgrst.db_schemas = public, admin, mfin, wfo`), views are all `security_invoker`, `authenticated` has USAGE on the four exposed schemas,
`authenticator` has **no** `pgrst.db_pre_request` yet, `storage.objects` is owned by `supabase_storage_admin` (and `postgres` is **not** a member of it — the migration's storage policy may need `supabase_storage_admin`; existing storage policies exist).

**Extra steps, in this order, on scratch only (each a [GATE] under §0b — apply, deploy and run are separate approvals):**

| Step | What | Pass criterion |
|---|---|---|
| **R5d** | Apply `280000`. Then `select rolconfig from pg_roles where rolname='authenticator'` and `select count(*) from pg_policies where policyname='must_change_password_guard'` and the storage policy | `pgrst.db_pre_request=admin.fn_pre_request_guard` present (**if not: set it by hand and `notify pgrst, 'reload config'`, and record that the migration could not**); ≈ 99 policies (35 + 23 + 41) + `storage.objects` |
| **R5d-http** | **Real HTTP proof of the hook** — sign in as a user carrying a temporary password, then `curl` a PostgREST table (`/rest/v1/employee…` with the `Accept-Profile` header) **and an RPC** (`/rest/v1/rpc/fn_my_profile`) with that user's real access token; repeat with the same user after `change-own-password` **without** refreshing the token, then with a refreshed token | flagged → **403** `42501` `must_change_password` on both; stale flagged token → still 403; refreshed → 200. **This is the only proof that layer 1 works.** |
| **R5e** | Apply `290000` | ≥ 1 `active_organization_only` policy per RLS-enabled `wfo` table that has `organization_id` |
| **R5f** | Apply `300000` (its preflight asserts the columns it needs and names any that are missing) | Completes; post-conditions pass; `select wfo.fn_employee_foundation_ready()` = true |
| **R7d / R7e / R7f** | Run the three suites, in that order, then **re-run R7, R7b, R7c** | Each `PASS`; R7/R7b/R7c unchanged. Review the INFO rows (`280000` `6.1`, `290000` `ORG-10b`) — routines / tables covered by the hook or a parent alone. Triage failures as the suites' `REHEARSAL:` guesses first; delete none. |
| **R8** | Redeploy the six Edge Functions (they now include the session guard and `provision-employee`'s replay lookup) | Unit tests already pass (119 Edge tests); on scratch: a flagged token → 403 from each, `change-own-password` still 200 |
| **R9c** | Mark one global role assignable as a platform administrator (`admin.fn_set_role_org_assignable`), create an employee **with** and **without** a login, add a login to the latter, grant and revoke a role, edit My Profile as an employee holding the self-service persona, switch organizations as an administrator of two | Matches the matrix; `BROWSER-VALIDATION-CHECKLIST.md` §1–§5 |
| **R10** | Rollback order **reverses** the apply order: `300000` → `290000` → `280000` → `270000` → … | Each guard passes; `280000`'s rollback refuses while a 300000 function exists (ordering guard) |
| **R11** | Re-apply `230000 … 300000` | Same results as the first pass |

**Known risks to record at go/no-go** (also in the checkpoint report): the hook is a platform setting whose activation is unproven until R5d-http; while it is inactive a flagged session
is still stopped for tables (restrictive RLS) and privilege-gated RPCs, but not for a routine that reads `auth.uid()` directly (for example `admin.fn_update_own_profile`, `admin.fn_record_*`, the retired `fn_onboard_organization` / `fn_set_organization_status` family — the `6.1` list is the authoritative
count on the scratch copy); MFIN and `admin.*` table policies are **not** narrowed to the active organization by `290000` (a person with MFIN privileges in two organizations still reads both through the tables — the MFIN RPCs already use the active organization); a session already signed in when an administrator sets a temporary password is refused by the database until its next token refresh (fail-closed, but the screen shows errors until then).

---

## 0e. THE CURRENT RUNBOOK — full sequence `225000` → `320000` (added 2026-09-26; supersedes §3's command plan and F1/F1b in §5, which describe the pre-`320000` wizard contract; nothing below has been run)

This section is self-contained: read it top to bottom and it is the whole rehearsal. §0 (ground rules), §1 (decisions) and §2 (the wrong-database
guard) still apply and are not repeated in full — only extended where the guard needs to know about the newer objects.

### 0e.1 Preconditions and the hard safety guard

Before anything else, three facts must hold, checked in this order, and the rehearsal stops if any is false:

1. **This is not project `ftvphmlllttgtpmmgzvp` (DruthionOne).** Extend the `reh()` wrapper (§2) with an explicit id check, not just the marker
   schema — a marker proves *a* rehearsal was set up; it does not prove *this* connection string is scratch:
   ```sh
   reh() {
     [ "$(psql "$REH_DB_URL" -tA -c "select current_database() || ':' || (select oid from pg_database where datname = current_database())")" != "" ] || return 1
     [ "$(psql "$REH_DB_URL" -tA -c "select to_regnamespace('zz_rehearsal_marker') is not null")" = "t" ] \
       || { echo "REFUSING: zz_rehearsal_marker not found — this is not the rehearsal database"; return 1; }
     case "$REH_DB_URL" in *ftvphmlllttgtpmmgzvp*) echo "REFUSING: REH_DB_URL names the production project ref"; return 1 ;; esac
     psql "$REH_DB_URL" -v ON_ERROR_STOP=1 "$@"
   }
   ```
2. **SSN (`jyfzglsougbnqvpansps`) is out of scope entirely** — never a rehearsal target, never queried, never restored to or from.
3. **The scratch project is a fresh restore, not a migration replay.** The live migration ledger is unreliable (`list_migrations` under-reports
   what is actually live — confirmed 2026-09-24/25: it showed 19 versions ending `20260924053628` while the live schema already had objects
   through `20260930220000`). A scratch project built by replaying the ledger would start from the wrong baseline. Restore it from a **recent
   production backup** (Supabase dashboard → Backups → *Restore to new project*), never from `supabase db push` against an empty database.

Nothing in 0e.1–0e.10 may run until you approve A1 (restore) explicitly — see §0b, which this section extends rather than replaces.

### 0e.2 Baseline read-only checks — BEFORE any migration touches the scratch copy

Run `supabase/audits/legacy_profile_table_inventory_2026-09-26.sql` in full (it is read-only by construction) through `reh -f`, and record:

| Check | Expected on a fresh restore | Section of the script |
|---|---|---|
| `admin.app_user` vs `admin.app_user_old` | Whichever the backup's live source had at backup time — **on the 2026-09-26 production state this is `app_user_old` only** | §1 |
| Auth UUID linkage (`auth_user_id` present on `user_role`, `user_organization`, `wfo_employee`) | Columns exist (from `230000`, if the backup postdates it — it does not, so they will be **absent**) | §6 |
| `wfo.wfo_employee` row count and columns | **0 rows** on the current production data | §7 (and a bare `select count(*) from wfo.wfo_employee`) |
| Organization membership, administrator role, application provisioning for the platform administrator | One row: org `DRUTHI-ROOT` (id 2), roles `ADMIN, PLATFORM_ADMINISTRATOR`, `workforce_provisioned = true`, `has_employee = false` | §7 |
| Required functions / RLS policies / storage policies / grants | 39 functions naming the legacy table, 24 policies on 21 tables, 2 storage policies, ~40 unconstrained legacy-id columns — the exact lists in §2–§5 | §2–§5 |

This is the **only** legitimate use of the legacy table's name at this stage: reading it to confirm the baseline matches what every migration's
preflight assumes. Save the output; R3 (below) diffs against it after each stage.

### 0e.3 The exact migration application sequence (version-controlled files only — no manual table edits, ever)

| Step | Migration | Command | Post-condition proof |
|---|---|---|---|
| M0 | `20260930225000_legacy_profile_table_name_reconciliation.sql` | `reh -f supabase/migrations/20260930225000_legacy_profile_table_name_reconciliation.sql` | `select to_regclass('admin.app_user')` is not null; `select admin.fn_caller_user_id()` no longer raises `42P01` |
| M1 | `20260930230000_auth_uuid_identity_core.sql` | `reh -f …230000….sql` | its own G.3 post-conditions (raise + rollback otherwise); `select count(*) from admin.user_role where auth_user_id is null` = 0 |
| M2 | `20260930240000_credential_reset_authorization.sql` | `reh -f …240000….sql` | `admin.fn_can_reset_user_credentials(bigint)` exists, `anon`/`service_role` cannot execute it |
| M3 | `20260930250000_onboarding_and_employee_provisioning.sql` | `reh -f …250000….sql` | `select default_admin_role_code from admin.application where application_code='ROOT'` = `DTS_CORE_ADMIN` |
| M4 | `20260930260000_wfo_work_location_reference.sql` | `reh -f …260000….sql` | column, trigger and ACLs post-conditions pass; `wfo.fn_work_locations()` exists |
| M5 | `20260930270000_employee_login_atomicity_and_provenance.sql` | `reh -f …270000….sql` | `wfo.fn_provision_employee` calls `fn_assert_login_provenance` (its own post-condition asserts this) |
| M6 | `20260930280000_server_enforced_password_change_guard.sql` | `reh -f …280000….sql` | `select rolconfig from pg_roles where rolname='authenticator'` contains `pgrst.db_pre_request=admin.fn_pre_request_guard` (**or** a logged WARNING if this role may not set it — then set it by hand before M9) |
| M7 | `20260930290000_wfo_active_organization_rls.sql` | `reh -f …290000….sql` | ≥ 1 `active_organization_only` policy per RLS-enabled `wfo` table with `organization_id` |
| M8 | `20260930300000_wfo_employee_profile_foundation.sql` | `reh -f …300000….sql` | `select wfo.fn_employee_foundation_ready()` = true |
| M9 | `20260930305000_wfo_employee_auth_identity_model.sql` | `reh -f …305000….sql` | see 0e.6 — the suite, not a one-liner; minimally: `select to_regprocedure('wfo.fn_is_own_employee_record(bigint,uuid)')` is not null and no `wfo`/`storage.objects` policy still names the legacy identity |
| M10 | `20260930310000_backfill_organization_administrator_employees.sql` | `reh -f …310000….sql` | **the platform administrator now has an employee row**: `select count(*) from wfo.wfo_employee where auth_user_id = (select auth_user_id from admin.app_user where user_id = 1)` = 1, `app_user_id` on that row is NULL |
| M11 | `20260930320000_organization_setup_access_configuration.sql` | `reh -f …320000….sql` | `select position('fn_assert_login_provenance' in prosrc) > 0 from pg_proc where oid = 'admin.fn_complete_organization_setup(jsonb)'::regprocedure` |

`330000` (the photo proposal) is **not applied** — it is not a file in `migrations/`.

### 0e.4 The exact paired rollback sequence and stop conditions

Reverse of 0e.3, run only on scratch, only to prove the round trip (§0e.9 decides whether it is ever needed for real):

| Step | Rollback | Stop condition it enforces (from the file itself) |
|---|---|---|
| RB1 | `…320000..._rollback.sql` | md5 guard: refuses if `fn_complete_organization_setup` changed since `320000` |
| RB2 | `…310000..._rollback.sql` | removes only PRISTINE backfilled employees (unedited, unreferenced); anything else is **kept** and logged, never force-deleted |
| RB3 | `…305000..._rollback.sql` | **must run before `225000`'s rollback if that were ever attempted** — its restored functions and policies assume `admin.app_user` under that name |
| RB4 | `…300000..._rollback.sql` | md5 guards on `fn_provision_employee`, `fn_my_profile_summary` |
| RB5 | `…290000..._rollback.sql` | drops `active_organization_only`; **run before `280000`'s rollback** (290000's policies call `280000`'s guard function) |
| RB6 | `…280000..._rollback.sql` | refuses if `300000`'s functions (`fn_my_profile`, `fn_assignable_roles`) still exist — roll back 300000/290000 first |
| RB7 | `…270000..._rollback.sql` | md5 guard on `fn_provision_employee` |
| RB8 | `…260000..._rollback.sql` | md5 guard on `fn_create_employee_record` |
| RB9 | `…250000..._rollback.sql` | md5 guards on `fn_complete_organization_setup`, `fn_provision_employee`, `fn_provision_app_user_from_request` |
| RB10 | `…240000..._rollback.sql` | drops `fn_can_reset_user_credentials` |
| RB11 | `…230000..._rollback.sql` | the largest one; restores ~15 function bodies verbatim behind md5 guards |
| RB12 | `…225000..._rollback.sql` | refuses if `admin.fn_auth_user_is_active(uuid)` still exists (i.e. `230000`+ is still applied) — this must be the LAST rollback, if run at all |

**After the round trip, re-apply forward (0e.3 again) and confirm identical results** before deciding anything about production.

### 0e.5 What each stage's SQL suite proves, and when to run it

Run these **as they become applicable**, and re-run the earlier ones after each later migration to catch a regression:

| After | Suite | Checks | Notes |
|---|---|---|---|
| M3 | `onboarding_provisioning_test.sql` | 86 | re-run after M4, M5 |
| M4 | `work_location_260000_test.sql` | 33 | |
| M5 | `employee_login_atomicity_270000_test.sql` | 46 | |
| M6 | `foundation_auth_guard_280000_test.sql` | 51 | AUTH-01..06, LOGIN-07 |
| M7 | `foundation_org_scope_290000_test.sql` | 31 | ORG-01..06, ORG-10 |
| M8 | `foundation_employee_profile_300000_test.sql` | 107 | EMP-*, PROV-*, PROF-* |
| **M9** | **`wfo_employee_auth_identity_model_305000_test.sql`** | **44** | AUTHID-01..16 — run this one twice: once right after M9, once again after M10/M11 to prove the retired-path and backfill behaviour did not regress it |
| **M10** | **`org_admin_employee_backfill_310000_test.sql`** | **35** | BF-01..12 — **this is the suite that proves the live administrator gets an employee**; its fixtures build synthetic administrators-without-employees the same shape as the real one |
| **M11** | **`org_setup_access_configuration_320000_test.sql`** | **34** | OB-01..09 |

Total: **367 SQL checks** across 9 suites. Every one must report `PASS`; a suite is never edited to remove a check to reach green — see
[[test_reporting_and_approval_gates]] (this repository's standing rule, not new for this rehearsal).

### 0e.6 Edge Function deployment — scratch only, after 0e.3 and 0e.5 both pass

Deploy all six functions (`onboard-organization`, `provision-employee`, `provision-app-user`, `create-app-user`, `set-user-password`,
`change-own-password`) to the scratch project ref only, `verify_jwt=true`, with the scratch project's own secrets (`SITE_URL`,
`INVITATION_FROM_EMAIL`, `SUPPORT_EMAIL`, the e-mail provider key). Then:
- `npx vitest run supabase/functions` locally must already show 7/7 files, 123/123 tests (it does, as of this session — see the checkpoint report)
  before deploying; deployment does not re-prove that, it proves the deployed bundle matches.
- Re-run `supabase/rehearsal/verify_app_metadata_merge.mjs` against scratch (proves the `app_metadata` merge and the atomic mint, now for
  `onboard-organization` too, which mints WITH the password since this session's rewrite — the script's step 6 pattern applies to both functions).

### 0e.7 Frontend contract mismatch — found 2026-09-26, FIXED the same day

`OrganizationOnboardingWizard.tsx`, `organization.service.ts` and `organization.types.ts` were still built against the retired contract (optional
`adminPassword`, `result.adminSetup` / `result.passwordNotApplied` / `SETUP_EMAIL_COPY`). Updated to the current one: `adminPassword` is required
(shared 6-character policy), the success screen always shows "the password you set is active" with no email/`passwordNotApplied` branch, and the
request/response types carry `globalRoleIds` / `companyRoles` / `workforce_provisioned` / `administrator_sees_employees` instead. **The access
configuration (global/company role picker) is NOT collected by the wizard yet** — the request sends empty lists, which the server already handles
correctly (proven by `org_setup_access_configuration_320000_test.sql` OB-09-adjacent cases and by the Edge suite's "with no access configuration
at all" test); building that picker needs a role catalogue scoped to "globally assignable, for the applications just chosen" that does not exist
as a safe read today, and is left for a separate, reviewed pass. F1/F1b in §5 describe the OLD behaviour and are still stale (superseded by 0e.8).
**Journey #2 in 0e.8 can now be exercised through the actual wizard UI**, proven at the test level by
`OrganizationOnboardingWizard.test.tsx` (22 tests, all passing against the current contract, including the full three-step flow with a required
password and the access-configuration fields explicitly empty).

### 0e.8 Manual validation journeys (real sessions, scratch project; curl for anything the frontend does not yet support per 0e.7)

| # | Journey | Expected |
|---|---|---|
| J1 | **The existing System Administrator becomes an employee purely through M10.** Before M10: `select count(*) from wfo.wfo_employee` = 0. After M10, with no browser action at all | Exactly one employee row for the platform administrator, in organization `DRUTHI-ROOT`, `auth_user_id` set, `app_user_id` NULL, employee number `EMP-000001` (or the next free number) |
| J2 | **Create organization**, through the wizard UI (fixed in 0e.7): code, name, administrator identity + a required temporary password, applications | 200; the administrator can sign in with the typed password and is forced to `Change your password`; after changing it, `/wfo/people/employees` shows them as employee #1 of the new organization. `globalRoleIds`/`companyRoles` are not yet reachable from the UI (0e.7) — exercise those two fields via `curl` if they need rehearsing before the picker is built |
| J3 | **Employee without a login** — Workforce → New Employee, login toggle off | Employee created; `auth_user_id` and `app_user_id` both NULL; no Auth user, membership or role anywhere |
| J4 | **Employee with a login** — New Employee, login toggle on, password typed | ONE Auth Admin call; the account is created WITH that password and forced to change it; the employee is keyed by `auth_user_id`; `app_user_id` NULL |
| J5 | **Add Login** to the J3 employee | The SAME `employee_id` gets `auth_user_id`; `select count(*) from wfo.wfo_employee where work_email = '<J3's email>'` is still 1 |
| J6 | **Role assignment from the Employee screen** — Access and Roles panel | Only global roles a platform administrator marked `org_assignable`, and only company roles owned by the ACTIVE organization, are offered; granting a role the caller does not dominate is refused (42501) |
| J7 | **Interface access after a grant** — sign in as the employee granted a role in J6 | Sees exactly the interfaces/privileges that role's `RolePrivilegePreview` promised before the grant, nothing more |
| J8 | **Password activation / forced change / change with current password** | Covered by F6d/F6e/F6f in §5, unchanged by this session's work — re-run them |
| J9 | **Forgot-password e-mail** (the ordinary sign-in page link, unrelated to onboarding) | Supabase's own recovery e-mail; landing on `ResetPasswordPage`; unaffected by anything in this session (`onboard-organization`'s own recovery-email step was removed, but the sign-in page's independent "Forgot password?" link was never part of that function) |
| J10 | **MFIN-only Auth user has no WFO employee record.** Create an app user through `create-app-user` with only an MFIN role, no Workforce role | `select count(*) from wfo.wfo_employee where auth_user_id = '<that user's auth id>'` = 0, and M10's backfill (re-run dry: `select * from wfo.fn_backfill_organization_administrators(true)`) never lists them (no administrator role) |
| J11 | **Cross-organization data and access are denied.** An administrator of org A, also a member of org B without B being primary, tries every read/write in 0e.5's `AUTHID-09`/`AUTHID-10`/`ORG-04`..`ORG-06` scenarios through the browser network tab, not just SQL | Zero rows / refused, exactly as the SQL suites already proved statically |

### 0e.9 Acceptance criteria and go/no-go

**Go** requires all of:
- 0e.3 completes with every listed post-condition true, in order, on a database restored per 0e.1.3 (never a migration replay).
- 0e.5's 367 checks are 367/367 `PASS`, with the §0c-style honesty rule: a run that fails once and passes on retry is recorded as an unexplained
  event, not smoothed over.
- 0e.6's Edge deployment matches the 123/123 local result.
- 0e.4's round trip (rollback then re-apply) reproduces 0e.3's results exactly.
- J1–J11 in 0e.8 all behave as written, with evidence (the browser checklist's own rule: no evidence, no PASS).
- No unresolved item in 0e.10 is classified as a migration or Edge Function defect.

**No-go, and what it means:**
- Any SQL suite check fails and is a genuine migration defect (0e.10) → fix the migration, do not patch the suite, re-rehearse from M0.
- 0e.6 or J2 cannot be exercised because of 0e.7 → production apply of `225000`–`320000` can still proceed (they are backend-only and the
  wizard mismatch is a frontend bug, not a data-safety issue), but the frontend must not be pointed at production until the wizard is fixed.
- A rollback in 0e.4 does not reach its post-conditions → do not apply forward to production until the rollback is fixed; a migration nobody can
  safely undo is not forward-only in the sense this repository requires.

### 0e.10 Failure-triage table

When something fails during the rehearsal, classify it here before deciding what to fix:

| Symptom | Test/setup assumption (fix the suite) | Migration defect (fix the `.sql`, re-author, do not edit history) | Edge Function defect (fix the `.ts`) | Frontend defect (separate, authorized pass) |
|---|---|---|---|---|
| A suite's fixture-building step itself errors (e.g. `pg_temp.mkadmin_without_employee`) | Likely — the suites guess at live data shapes (`REHEARSAL:` comments mark every guess) | Possible if the fixture calls a function whose signature changed | — | — |
| A suite's `chk()` assertion is `false` but the fixture built cleanly | Rarely — only if the check itself encodes a wrong expectation | **Usually** — the migration's actual behavior does not match its own documented intent | — | — |
| An Edge Function test fails locally (already run this session: 0) | — | — | Check request/response shape against the migration's actual RPC contract first | — |
| A deployed Edge Function behaves differently from its local test run | Compare Deno version / secrets on scratch vs the test double | Confirm the deployed migration set matches what the function assumes (`checkLoginProvisioning`-style version markers) | Likely a secrets/environment gap, not a code defect | — |
| The wizard renders wrong or the request is refused with no typed password | — | — | — | **Confirmed, see 0e.7** — the wizard predates this session's Edge Function rewrite |
| A manual journey (0e.8) fails but its equivalent SQL/Edge check passed | — | — | Check the Edge Function's mapping of the RPC's error text | Likely — the browser layer adds its own validation/copy |
| Rollback stops with "has been changed since" | — | Someone (a later migration, or a live hand-edit) changed the function after this migration ran — reconcile by hand, never force the rollback | — | — |

### 0e.11 Independent guard-coverage audit (2026-09-26) — every `authenticated`-executable function, checked, not assumed

`280000`'s header claims three layers (the PostgREST hook, restrictive RLS, and the RBAC engine) plus an Edge-side guard. Rather than trust that
prose, this is a **mechanical scan of the actual repo source**: every `grant execute … to authenticated` across every migration (last grant per
function wins, `revoke`s tracked the same way) was resolved to that function's **latest actual body**, and each body was checked for whether it
calls `admin.fn_session_must_change_password()` (Layer 3, direct) or a privilege/organization oracle that `280000` itself rewires to call it
(`fn_effective_interface_privileges`, `fn_caller_organization_id`, `fn_has_interface_privilege_in_org`, `fn_is_confirmed_administrator`,
`fn_user_holds_admin_role`, `fn_can_*`) — a transitive Layer 3. The script is `guard_audit.py` in this session's scratchpad; it can be re-run
against the repo at any time and takes no database connection.

**Result: 106 functions granted to `authenticated`. 65 covered (explicit or transitive Layer 3).** The other 41, by actual reason (not by guess):

| Count | Category | Enforcement in force | Verified how |
|---:|---|---|---|
| 4 | `wfo.fn_hire_employee`, `fn_link_employee_login`, `fn_request_employee_login`, `fn_eligible_app_users_for_employee` (retired `305000` stubs) | **N/A — unconditional refusal.** Read their bodies: each is `begin raise exception '…is retired…' using errcode = '0A000'; end;`. No table is read or written, flagged or not. | Body text, quoted above verbatim |
| 1 | `admin.fn_session_must_change_password()` itself | is the oracle | trivial |
| 3 | `admin.fn_record_login_event`, `fn_record_logout_event`, `fn_record_activity_ping` | **Layer 1 only, and this is INTENTIONAL** — `LOGIN-08`/`AUTH-06` require sign-out (and the login event that starts every session, flagged or not) to keep working for a flagged session | Read each body: they write only `app_audit.*` session rows keyed to the caller's own id, nothing privileged |
| 1 | `admin.fn_end_impersonation_session` | Layer 1 only, same reasoning (ending a session should not be blocked by the flag that exists to make people end sessions less-privileged ones) | Body reads: updates `admin.impersonation_session`/audit only |
| 9 | Read-only oracles returning a boolean/id, not a row (`fn_session_must_change_password` itself, `fn_effective_organization_application`, `fn_is_organization_effectively_active`, `fn_organization_has_no_role_holders`, `fn_role_assignable_in`, `fn_current_user_role_codes`, `fn_caller_user_id`, `fn_is_active_app_user`, `fn_employee_foundation_ready`) | Layer 1 only | Each body inspected; none returns a privileged row, all pre-date the Auth UUID / `280000` work |
| 2 | `admin.fn_bootstrap_register_administrator`, `admin.fn_platform_initialized` | Layer 1 + the separate `BOOTSTRAP_SETUP_TOKEN` secret gate at the Edge Function (`bootstrap-administrator`) — no existing flagged user is the caller in the intended flow | `docs/MFIN-PORT.md`-adjacent bootstrap docs; the Edge Function's own token check runs first |
| 16 | `mfin.*` internals (helpers behind `fn_mfin_read_org`/`fn_mfin_write_org`: `fn_mfin_org_of_*` ×8, `fn_mfin_oob_*_spec` ×5, `fn_mfin_is_active_app_user`, and 2 more) | Layer 1 only; **out of scope for this audit** — MFIN is the ported vendor tree (`CLAUDE.md` Rule 1); its own guard coverage is a separate, MFIN-owned decision, tracked in `ROADMAP.md` | Counted from the grant scan; bodies not individually re-read here |
| 1 | `admin.fn_provision_app_user_from_request(bigint)` (the retired 1-argument overload) | Documented elsewhere ([[auth_uuid_transition_decisions]]) as a refusing stub; **not independently re-read in this pass** — flagged as a gap in this audit's own coverage, not asserted as safe |
| **5** | **`admin.fn_update_own_profile`, `fn_set_organization_status`, `fn_save_organization_application`, `fn_onboard_organization`, `fn_complete_organization_onboarding`** | **Layer 1 ONLY, and Layer 2 does NOT back them up.** Each is `SECURITY DEFINER` and writes a real table (`admin.app_user`, `admin.organization`, `admin.organization_application`, and — the last two — a full legacy organization+administrator creation). A `SECURITY DEFINER` function's internal writes run as the function's OWNER, not as `authenticated`, so the `must_change_password_guard` RESTRICTIVE policy (which is scoped `to authenticated`) never evaluates inside them. **If the PostgREST pre-request hook is not active on a given project (`280000`'s own ⚠️: "a migration may not be permitted to ALTER ROLE authenticator"), a flagged session can call these five and make a real change.** This is the one finding this audit surfaces that the migration's own prose does not spell out as bluntly. | Read all five bodies; confirmed `security definer`, confirmed the write target, confirmed no guard call anywhere in the body |

**What this proves and what it does not.** It proves, from source, exactly which functions the RESTRICTIVE-policy/RBAC layers do *not* reach, and
why each one is or is not a real risk. It does **not** prove Layer 1 is active on any real project — that is still rehearsal step R5d-http
(0e.3, M6), the only thing that can. **Action before production apply:** either confirm Layer 1 is active via R5d-http, or add an explicit guard
call to the five real gaps in a follow-up migration — this audit does not fix them, it locates them.

---

---

## 0. Ground rules

1. **DruthionOne (`ftvphmlllttgtpmmgzvp`) is never a target of this plan.** It is the *source* of the copy, read-only.
   SSN (`jyfzglsougbnqvpansps`) is out of scope entirely.
2. **A migration-replay branch will NOT match live.** The migration ledger is unreliable (verified: live state is only
   knowable from `pg_proc`/catalog, not from `supabase_migrations`). A Supabase branch built by replaying
   `supabase/migrations/` would rehearse against a database that is not the one we will change. The rehearsal
   database must therefore be a **restored copy of live data and schema**.
3. **Every step runs against the scratch project only, behind a guard** (§2). The guard exists because the one
   mistake this plan must make impossible is running a step against live.
4. Nothing is "fixed up" in place to get a step green. A failing step is a finding; the fix is a new commit to the
   migration/rollback, and the rehearsal restarts from a fresh restore (R1).

## 1. Decisions needed from you before anything starts

| # | Decision | My recommendation |
|---|---|---|
| D1 | **[GATE]** Create/restore a paid scratch project? | Yes — a *restore of a live backup into a new project* (dashboard → Database → Backups → *Restore to new project*), named `druthionone-rehearsal-<date>`. A `pg_dump | psql` copy is the fallback if backups/PITR are unavailable on the plan. |
| D2 | **[GATE]** Free local step R0 (WASM/Postgres smoke test of the three migrations' DDL order against a stubbed `auth` schema)? | Optional and low value (no real `auth` schema, no Supabase roles/RLS); skip unless you want a free syntax-level pre-check. `pglast` already parses everything. |
| D3 | **[GATE]** May I deploy the SIX Edge Functions **to the scratch project only** (R8)? | Yes, scratch only. Production deploy is a separate later approval. |
| D4 | Who runs `pg_dump`/restore against live if backups can't be restored to a new project? | You (I have no live connection string, and it should stay that way). |

## 2. The wrong-database guard

Immediately after the scratch project exists, create a marker that **live does not have**:

```sh
export REH_DB_URL='postgresql://postgres:…@db.<scratch-ref>.supabase.co:5432/postgres'   # scratch ONLY
psql "$REH_DB_URL" -v ON_ERROR_STOP=1 -c "create schema zz_rehearsal_marker;"
```

Every later step is run through this wrapper, which refuses to run unless the marker exists:

```sh
reh() {   # usage: reh -f file.sql   |   reh -c "select 1"
  [ "$(psql "$REH_DB_URL" -tA -c "select to_regnamespace('zz_rehearsal_marker') is not null")" = "t" ] \
    || { echo "REFUSING: zz_rehearsal_marker not found — this is not the rehearsal database"; return 1; }
  psql "$REH_DB_URL" -v ON_ERROR_STOP=1 "$@"
}
```

(Live has no such schema, so pointing `REH_DB_URL` at live by mistake makes every step abort before it runs.)

## 3. Command plan

| Step | What | Command / action | Pass criterion |
|---|---|---|---|
| **R1 [GATE]** | Restore live backup to a new scratch project; add marker (§2) | dashboard restore; `psql … create schema zz_rehearsal_marker` | Project up; `select count(*) from admin.app_user` = 8 (as of 2026-09-25), `admin.user_creation_request` empty |
| **R2** | Copy sanity vs live (read-only on live) | compare row counts of `admin.organization`, `admin.app_user`, `admin.user_role`, `admin.user_organization`, `wfo.wfo_employee` on both | Equal (if live moved since the backup, note it — not a stop) |
| **R3** | **Baseline drift check** | `reh -f supabase/tests/rehearsal_baseline_md5_check.sql` | `NOTICE: Baseline check passed: all 25 functions match…`. *(I ran the equivalent read-only SELECT against live on 2026-09-25: 25/25 match.)* Any DRIFTED/MISSING ⇒ **STOP**: the rollback pre-images no longer describe live. |
| **R4** | Apply 230000 | `reh -f supabase/migrations/20260930230000_auth_uuid_identity_core.sql` | Completes; its own G.3 post-conditions pass (they raise and roll the transaction back otherwise). Record: `select count(*) from admin.user_role where auth_user_id is null` = 0, same for `user_organization`, `user_context`, `wfo.wfo_employee` rows that have an `app_user_id`. |
| **R5** | Apply 240000, then 250000 | `reh -f …240000….sql` then `reh -f …250000….sql` | Both complete; 250000's post-conditions pass. `select default_admin_role_code from admin.application where application_code='ROOT'` = `DTS_CORE_ADMIN`. |
| **R5b** | Apply 260000 | `reh -f …260000….sql` | Completes; its post-conditions pass (column, trigger, ACLs). Then, as a user holding `WFO_HR_EMPLOYEE` READ **and no MFIN grant**: `select * from wfo.fn_work_locations()` returns that organization's locations and no other's; the same user's `select * from admin.organization_location` still returns nothing (policy untouched). Insert a `wfo_employee` with another organization's `work_location_id` → `23514`; with an inactive one → `23514`. **Legacy text is retired:** an insert with a non-blank `work_location` → `23514`; an update that sets it to a new non-null value → `23514`; an update that clears it (NULL) succeeds; an update of an old row that leaves it alone succeeds; `fn_provision_employee` / `fn_complete_organization_setup` with a `work_location` key in the employee object → `23514`, and without it → the employee is created with `work_location_id` (and `work_location`) NULL. |
| **R5c** | Apply 270000 | `reh -f …270000….sql` | Completes; its preflight (the `250000` `fn_provision_employee` body md5 is `ae89b5f8…`, or already the `270000` one) and post-conditions pass (ACLs; `fn_provision_employee` calls the provenance check). `select md5(replace(prosrc, E'\r', '')) from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure` = the value in the `270000` rollback guard. |
| **R6** | ACL audit of every new function | `select p.oid::regprocedure, p.proacl from pg_proc p where p.pronamespace in ('admin'::regnamespace,'wfo'::regnamespace) and p.proname in ('fn_auth_user_is_active','fn_user_holds_admin_role','fn_legacy_user_id_for','fn_effective_interface_privileges','fn_assert_identity_pair','fn_sync_employee_auth_user_id','fn_grant_application_admin_access_core','fn_can_reset_user_credentials','fn_complete_organization_setup','fn_provision_app_user_from_request','fn_create_login_profile','fn_ensure_organization_application','fn_create_employee_record','fn_can_provision_employee','fn_eligible_logins_for_employee','fn_provision_employee','fn_assert_login_provenance','fn_can_provision_employee_login')` | No `=X/…` (PUBLIC) entry on any row. Internal helpers (incl. `fn_assert_login_provenance`): `postgres` only. Client-facing: `authenticated` + `postgres`. |
| **R7** | **The SQL behaviour suite** | `reh -f supabase/tests/onboarding_provisioning_test.sql` (connect as `postgres`; it seeds and rolls back) | 86 checks, all `PASS` — see §4. First run is expected to need fixes to the *test's* guesses (marked `REHEARSAL:` in the file); triage each failure as test-guess vs migration defect. |
| **R7b** | **The 260000 SQL suite** | `reh -f supabase/tests/work_location_260000_test.sql` | 33 checks, all `PASS` (§0a). Run **after** R5b. Then **re-run R7** with 260000 applied: still 86/86, or the difference is a 260000 regression. |
| **R7c** | **The 270000 SQL suite** | `reh -f supabase/tests/employee_login_atomicity_270000_test.sql`, then **re-run R7** with 270000 applied | 46 checks, all `PASS` (§0a); R7 still 86/86 — its `new`-mode calls now use stamped identities, so a failure there that is a *provenance* refusal means the stamp helper, not the migration, is wrong. 3.3 and 5.12 (the credential gate) are the two checks most likely to need a `REHEARSAL:` fix: they build "equal access" from each application's default administrator role. |
| **R8 [GATE]** | Edge Functions on scratch only | `supabase functions deploy <name> --project-ref <scratch-ref>` for the six functions, with `verify_jwt` = **true** for all six (matches live `onboard-organization`, `create-app-user`, `set-user-password`, `provision-app-user`); secrets on the scratch project: `SITE_URL`, `INVITATION_FROM_EMAIL`, `SUPPORT_EMAIL` (`SUPABASE_URL/ANON/SERVICE_ROLE` are injected). **Only after R5c:** `provision-employee` fails closed (503) against a database without `270000`. | Deploy succeeds; `list_edge_functions` shows the five at the new version |
| **R8b** | **Auth `app_metadata` MERGE validation** | `REHEARSAL_APPROVED=yes-scratch-only REHEARSAL_SCRATCH_REF=<ref> SUPABASE_URL=https://<ref>.supabase.co SUPABASE_SERVICE_ROLE_KEY=… SUPABASE_ANON_KEY=… node supabase/rehearsal/verify_app_metadata_merge.mjs` | Exit 0: every check `PASS` — the flag is set true then false, **while `provider`, `providers`, an unrelated marker key and `user_metadata` survive both updates**; the sign-in response carries `app_metadata.must_change_password === true`; a user editing their own `user_metadata` does **not** clear it. **Step 6:** the single `createUser` call `provision-employee` makes is accepted, the nested `provisioning` stamp is stored intact beside `provider`/`providers`, the user signs in at once with that password (and the response carries `must_change_password: true`), and a user editing `user_metadata` cannot change the stamp. **A `6*` failure ⇒ STOP:** `provision-employee` cannot mint atomically as written. **Exit 1 with a `MERGE` failure ⇒ STOP:** the Auth admin update replaces `app_metadata`; the three setters (`set-user-password`, `onboard-organization`, `change-own-password`) must read-merge-write (the script prints the fix) before anything is deployed. Exit 2 = the guard refused (wrong project) — fix the environment, never the guard. |
| **R9** | Flows under real JWTs (browser or curl) against scratch | §5 checklist | Every row in §5 behaves as written |
| **R9b** | **Manual browser validation** | `supabase/rehearsal/BROWSER-VALIDATION-CHECKLIST.md` (frontend pointed at scratch) | Every row `PASS` with evidence: dark mode; forced-password-change redirection; employee create/edit; organization switching; empty-location behaviour. **Never recorded as done unless a browser was actually driven.** |
| **R10** | **Rollback round trip** | `reh -f …270000…_rollback.sql` → **now call the still-deployed `provision-employee`: it must answer 503 (`not-upgraded`) and mint nothing** (its pre-flight function no longer exists) → `reh -f …260000…_rollback.sql` → `reh -f …250000…_rollback.sql` → `reh -f …240000…_rollback.sql` → `reh -f …230000…_rollback.sql`, then `reh -f supabase/tests/rehearsal_baseline_md5_check.sql` | Each rollback completes and passes its own post-conditions (`270000`'s restores the `250000` `fn_provision_employee` body, md5 `ae89b5f8…`); the fail-closed answer is observed; the baseline check passes again (25/25 identical to live) |
| **R11** | Re-apply forward after the round trip | R4 → R5 → R5b → R5c → R7 → R7c again | Same results as the first pass (proves the rollbacks leave no residue that breaks re-apply) |
| **R12 [GATE]** | Teardown | delete the scratch project | Cost stops. Nothing of live was ever touched. |

Total expected wall-clock: an afternoon; the only paid resource is the scratch project for that time.

## 4. Expected test matrix

### 4a. Automated, already run in the repo (no database)

| Suite | Result — most recent run 2026-09-26 (after migration 270000 and the Add Login work) |
|---|---|
| `npm run build` (`tsc -b` + vite) | **passes** |
| Edge Function tests (`npx vitest run supabase/functions`) | **93 / 93** on 5 consecutive runs, verbose logs saved (onboard-organization 21, **provision-employee 27**, provision-app-user 16, create-app-user 10, set-user-password 10, change-own-password 9). Mutation check on `provision-employee`: 5 deliberate breaks (random secret instead of the typed password; wrong stamped caller; no cleanup delete; fail-open without the pre-flight; Add Login sending employee details) were **each caught** by 2–4 tests, and the file was restored byte-for-byte. **The single unexplained failure of 2026-09-25 (§0c U1) is still unexplained** — these 5 green runs do not explain it; it is not "resolved". |
| Edge typecheck (strict `tsc`, a temporary config mapping the esm.sh import to the local package; a planted-error probe confirmed it bites) | **passes for `provision-employee` (re-run 2026-09-26)**. The other three (onboard-organization, change-own-password, set-user-password) were not touched and **not re-run** |
| Frontend + Edge (`npx vitest run`) | **2330 pass, 4 fail (2334)** — the same 4 (SignUpPage ×1, UserCreationRequestForm ×3), **re-verified 2026-09-26 to fail identically on a clean checkout of `HEAD` `36a2c53`** (a temporary worktree); none is in code touched by this work |
| `npm run lint` | **2 errors, both pre-existing and in files this work did not touch** (`MembershipEditor.tsx:29` unused arg; `set-temporary-password/index.ts:16` `any`); 0 errors in any new/changed file |
| SQL syntax (`pglast`) for all migrations, rollbacks and the test files | **parses**, including — for `270000`, its rollback and both suites — every `DO` block and PL/pgSQL function body (one pre-existing `250000` body, `fn_provision_app_user_from_request`, cannot be resolved by `pglast`'s PL/pgSQL parser: schema-qualified `%rowtype`). **No SQL has been executed anywhere; parsing proves syntax, not behaviour.** |
| Browser / visual validation | **Not done.** `BROWSER-VALIDATION-CHECKLIST.md` is unrun; the unit tests use jsdom and mocks, and none renders real CSS, a real Auth session or a real redirect |

**Update — foundation work (`280000`–`300000`, My Profile, Access and Roles), later on 2026-09-26.** Nothing above was re-derived; these are the runs made after it:

| Suite | Result |
|---|---|
| `npm run build` | **passes** |
| Frontend + Edge (`npx vitest run --reporter=verbose`, log kept) | **2414 pass, 4 fail (2418)** — the **same 4** (SignUpPage ×1, UserCreationRequestForm ×3) that fail on a clean `HEAD`; none is in code this work touched. **Not "clean".** Edge suite alone: **119 / 119** in a run of its own and inside the full runs — this does **not** explain §0c U1, which stays open. |
| An event that WAS explained | One full run showed 3 `WfoMyProfilePage` failures (PROF-02/03/04) that passed in isolation. Cause found and fixed: the first tab was chosen in an effect, so under load a query could run in the frame before it existed. It is now derived while rendering; three further runs of `src/features/wfo src/features/auth supabase/functions` and one full-suite run show only the known SignUpPage failure (plus, in the full suite, the three known UserCreationRequestForm ones). |
| `npm run lint` | The same **2 pre-existing errors**; 0 in any file touched (the changed directories linted separately: clean) |
| SQL syntax (`pglast`, script kept in the session scratchpad) | Migrations `270000`–`300000`, their four rollbacks and the four SQL suites **parse**, including **every** `DO` block and PL/pgSQL body; a RAISE placeholder/argument mismatch is detected by libpg_query's own PL/pgSQL parser (self-tested with a known-bad input) and **none exists** in these files. The only text defect found in `280000` was two raw carriage-return bytes inside `E'…'` literals of its preflight (now `E'\r'`). Earlier files (`230000`, `250000`, `260000` and two rollbacks) still hit **pglast's own PL/pgSQL limits** (schema-qualified `%rowtype`; three trigger bodies whose dump does not decode) — parser artefacts, their statement-level parse passes, and they were not touched. **Parsing proves syntax, not behaviour.** |
| Replaced functions vs their **actual** predecessors | Scripted 2026-09-26: `280000` (four functions vs `230000`, no later redefinition), `270000` (`fn_provision_employee` vs `250000`), `300000` (`fn_provision_employee` vs `270000`, `fn_my_profile_summary` vs `110100`): every preflight carries both md5s, every rollback restores the predecessor **byte-for-byte** with an md5 guard; `fn_my_profile_summary` md5 also read from live: matches the `110100` body |

### 4b. SQL suite `onboarding_provisioning_test.sql` — 86 checks (to be run at R7)

| § | Requirement | Checks | Expected |
|---|---|---|---|
| 0 | Fixtures (platform admin, apps exist) | 2 | PASS |
| 1 | **1.** Org with only the mandatory Administration Hub | 4 | PASS: one org-app (ROOT), hub admin role reported granted |
| 2 | **2.** Multiple applications | 4 | PASS: ROOT+MFIN+WFO = 3 active, nothing else |
| 3 | **3.** ORG_ADMIN automatic; primary membership; employee | 5 | PASS |
| 4 | **4.** Configured admin role + full interfaces, per application | 10 | PASS for ROOT, MFIN, WFO; hub-only org has no MFIN/WFO interface |
| 5 | **5.** Switching: provisioned apps only, routes configured | 8 | PASS |
| 6 | **6.** Retry creates nothing twice | 5 | PASS: identical counts before/after; different admin on same code refused |
| 7 | **7.** Employee with login (+ atomic failure) — since 270000 with a provenance-stamped identity | 8 | PASS |
| 8 | **8.** Employee without login | 5 | PASS: employee only; roles-without-login refused |
| 9 | **9.** Convert existing user; no second Auth user — **the retired conversion path**: mode `existing` remains in the RPC, unchanged, with no screen behind it (see `docs/WFO-PERSON-CREATION-PATHS.md`); kept so records that predate the model can still be reconciled | 7 | PASS |
| 10 | **10.** Organization isolation | 7 | PASS (10.1–10.2 depend on RLS scoping not yet seen run) |
| 11 | Request provisioning: success, rollback at employee / membership / role step, employee linked / not, primary membership | 15 | PASS |
| 12 | Catalogue stays platform-admin-only for a DTS_CORE_ADMIN holder; primary-membership trigger | 6 | PASS |

### 4b-2. SQL suite `employee_login_atomicity_270000_test.sql` — 46 checks (to be run at R7c)

| § | What | Checks | Expected |
|---|---|---|---|
| 0 | Fixtures: platform admin, two organizations (MFIN + WFO), a Workforce role | 4 | PASS |
| 1 | Catalog: the three functions; the provenance helper is postgres-only; pre-flight and RPC are `authenticated`-only; the RPC reads **no** numeric key from its payload; the pre-flight is true for an administrator and false for a login with no organization | 6 | PASS |
| 2 | **G1** create: employee keyed by the Auth UUID, active primary membership, role granted, result names the Auth UUID (no numeric id), the `PASSWORD_SET_BY_ADMIN` audit row written **inside** the transaction (actor = caller's Auth UUID, request id recorded, no password), exactly one employee | 7 | PASS |
| 3 | **G1 rollback at each failure point**: pre-check (unassignable role), employee step (after profile + membership), credential gate (after everything, access equal to the creator's) — each leaves `0/0/0/0` employees/profiles/memberships/roles for the identity, no audit row, no employee gained | 5 | PASS (3.3 may need a `REHEARSAL:` fix) |
| 4 | **G2 provenance refused**: no stamp; stamped for another caller; request id mismatch; another purpose; older than 5 minutes; stamp only in `user_metadata`; no request id; identity already an employee | 8 | PASS |
| 5 | **G3 Add Login**: succeeds; same employee id/number and no employee gained; linked by Auth UUID with other data untouched; membership + role + audit; second Add Login refused (23505); another organization's employee not found (P0002); terminated refused; no employee id refused; unauthorized refused; unprovisioned application refused; credential gate refused with the employee left as it was | 13 | PASS |
| 6 | No duplicate employee per work email; no two employees share an Auth UUID; organization B's administrator still sees only B's rows | 3 | PASS |

### 4c. Migration self-checks and round trip

| Check | Expected |
|---|---|
| 230000 / 240000 / 250000 / 260000 / 270000 post-conditions | raise and roll back if false; a clean apply = all true |
| Baseline (R3) and after-rollback (R10) md5 check | 25/25 identical to live |
| Rollback limitations L1–L7 (listed in the 230000 rollback header) | documented, not failures: e.g. data written with an Auth UUID after the migration is *kept*, columns added are not dropped |

## 5. R9 flow checklist (real sessions, scratch project)

⚠️ **F1 and F1b describe the pre-`320000` `onboard-organization` contract (optional password, post-commit e-mail step, `adminSetup`/
`passwordNotApplied`) and are now stale — this session's rewrite requires the password up front and removed that step entirely. Use §0e.8's
J1–J11 instead; §0e.7 records the frontend wizard mismatch this created.**

| # | Flow | Expected |
|---|---|---|
| F1 | Platform admin → Create Organization wizard, only the hub, **with a password + confirmation in Step 2** | Org created; the typed password is applied **after** commit (result: `PASSWORD_SET`); the administrator can sign in with it; no recovery email; `auth.users.raw_app_meta_data.must_change_password = true` (**not** the legacy `app_user` column); one `PASSWORD_SET_BY_ADMIN` row in `user_activation_event`, with no password in it |
| F1b | Same wizard run by an org admin who does **not** dominate the new administrator (fewer privileges than the roles being granted) | Org still created; the password is **not** applied (`passwordNotApplied`), the completion screen says so, the recovery email is sent instead, and the typed password does **not** sign in |
| F2 | Same wizard, hub + MFIN + WFO | Three applications provisioned; result screen lists all three with admin role granted |
| F3 | Retry: press *Complete Organization Setup* twice (or reload mid-flight) | Second result identical; no duplicate rows (compare counts) |
| F4 | New administrator sets password from the email, signs in, selects the org | Launcher shows exactly the provisioned products; *Switch application* offered only with >1 |
| F5 | Each product opens at its configured route (`/admin/applications`, `/mfin`, `/wfo`) with the full administrator interface set | Yes; nothing from an unprovisioned product |
| F6 | Org admin → `/wfo/people/employees` → New Employee (the login toggle is **on** by default), **password + confirmation typed**, + a narrower role | ONE Auth Admin call creates the account **with that password** (no later update, no email); one transaction creates the employee, membership and role; `auth.users.raw_app_meta_data` shows `must_change_password: true` **and** a `provisioning` stamp (`purpose`, `caller` = the admin's Auth UUID, `request_id`, `created_at`); one `PASSWORD_SET_BY_ADMIN` audit row, written in the transaction, no password in it; the new employee is in the list immediately; the new user signs in with the typed password, is stopped at *Change your password*, and afterwards sees only that role's interfaces |
| F6g | Same page, as an HR user who does **not** dominate the new login (a role equal to or above their own) | **Refused** with "You cannot create this login: its access would equal or exceed your own…"; **nothing exists afterwards** — no `auth.users` row for that email, no profile, membership, employee or role; the Edge log shows the create then the cleanup delete under one `correlation_id` |
| F6h | **Add Login.** An employee created *without* a login → the key icon (or Manage Employee → *Add Application Login*) → *Add Login* | Three steps; the login email is pre-filled from the work email; on completion the **same** `employee_id` and `employee_number` now carry the Auth UUID (no second employee; the list still has one row); membership, role, stamp and audit row as F6; a second Add Login for that employee is refused; another organization's employee id sent by API is refused (P0002) and leaves no account |
| F6i | **Provenance.** With a real session, call `wfo.fn_provision_employee` **directly over REST** with `mode: 'new'` and the `auth_user_id` of an existing, unstamped Auth user (a second throwaway user) | Refused (`42501`, "That login identity was not created for this request."); nothing linked. Repeat with a request id that does not match the stamp — refused |
| F6b | Same page, an employee **with** a login → *Manage* → *Set New Password* | Refused with the credential-reset message for a peer/superior; accepted for a subordinate; the current password is never shown |
| F6d | **Forced password change.** Set a temporary password (F1, F6 or F6b), then sign in as that user in a **fresh browser** | Sign-in lands on *Change your password* and nothing else; typing `/admin`, `/mfin` or `/wfo` URLs still shows only that screen; a weak or mismatched pair is refused in the browser; a valid one succeeds, the app opens, and a second sign-in goes straight through. **Also verify in SQL, before and after:** `select raw_app_meta_data from auth.users where id = '<uuid>'` shows `must_change_password: true`, then `false`, **and the existing keys (`provider`, `providers`) are still there** — this is the one assumption not testable off-database (that the Auth admin update *merges* `app_metadata`). If it replaces instead, stop: the setters must send the whole object. |
| F6e | Sign in as a flagged user, then have an administrator set a *permanent* password (`mustChangePassword: false`) | The flag is cleared (`false`); the next sign-in goes straight through |
| F6f | Sign in as a *not* flagged user | Unchanged behaviour; no extra prompt |
| F1d | The organization wizard, Step 2 | **No Work Location input**, the explanatory text is shown, and the created administrator's employee has `work_location_id` and `work_location` both NULL |
| F6c | Same page, *Work Location* | Lists only this organization's active locations (empty state names MFIN → Locations when there are none — live had **0** rows on 2026-09-25); another organization's location id sent by API is refused; the list column shows the location name |
| F7 | Same page → **without login** | Employee only; no membership/role |
| F8 | **Conversion is gone.** Open `/wfo/people/employees` with the network tab recording | No *Available Users to Convert* section, no Convert button; **no request** to `fn_eligible_logins_for_employee`, `fn_eligible_app_users_for_employee` or `fn_link_employee_login`; the only login-creating calls are `provision-employee` (New Employee, Add Login) and `fn_provision_employee` with mode `none` |
| F9 | Org admin of org B tries to open org A's employee/app/role data (URL and API) | Empty / refused |
| F10 | Failure injection: make the role step fail (deactivate the selected role between load and submit) | Clear error; no employee, profile, membership or auth user remains (the Edge Function deletes the identity it minted) |
| F11 | **Request provisioning** (user-creation-request → approve → provision) | **Requires the frontend repoint in §6 first**; via the `provision-app-user` Edge Function: Auth user, then one transaction, then email |

## 6. Deploy coupling and known open items (report, not fixed)

1. **`provisionAppUserFromRequest` — repointed, committed in `8cce1a7`.** It calls the `provision-app-user` Edge Function (`action: 'provision'`) instead of the retired one-argument RPC (`user-creation-request.service.ts` and its test). It must ship in the **same release** as 250000, and F11 depends on it.
2. **Migrations and Edge Functions must ship together.** `onboard-organization`, `provision-employee`, `provision-app-user` call RPCs that exist only after 250000; the old deployed versions call functions whose behaviour 230000/250000 change. **`provision-employee` additionally needs `270000`:** it fails closed (503) without it, and the screens show *Upgrade pending* (their probe is the same function) — so New Employee and Add Login stay visible and never fake success before the upgrade.
3. **`provision-employee` is new** (not deployed anywhere). Live has 8 functions (`signup-user`, `provision-app-user`, `bootstrap-administrator`, `set-temporary-password`, `create-app-user`, `set-user-password`, `onboard-organization`, `delete-organization`); `bootstrap-administrator` calls RPCs that do not exist live and stays inert.
4. **`user_creation_request` has never been exercised** (empty live). Two conflicting `status` CHECK constraints exist on it (the older one rejects `Invitation Cancelled`). Section 11 of the SQL suite is its first real run.
5. **Existing organizations are not backfilled** with `DTS_CORE_ADMIN`; `fn_provisioning_diagnostics` will (accurately) warn about them.
6. **Application launch paths are static in `product-catalog.ts`** (`/admin/applications`, `/mfin`, `/wfo`); they equal the configured `application.route` values today but are not read from that column. Druthi.ai is a static "coming soon" card with no application row wiring — it cannot be a switch target.

## 7. Go / no-go for production

Go only if **all** of these hold: R3 passes on the *final* copy (no drift); R7 is 86/86, R7b is 33/33 **and** R7c is 46/46 (or every failure is triaged to a test-guess and the
test corrected — never deleted); **R8b exits 0** (the Auth admin update merges `app_metadata`); R10 returns to the live baseline (with the fail-closed check observed) and R11 repeats R4–R7c with the
same results; F1–F11, F1d, F6c–F6i pass; **R9b's browser checklist is fully `PASS` with evidence**; §6 item 1 is committed and ships in the same release; and
the unexplained Edge-suite event (§0c U1) has either been explained or been observed *not* to recur across the rehearsal's runs. Then a separate approval covers
applying to production and deploying to production, in the order `230000 → 240000 → 250000 → 260000 → 270000 → Edge deploy` (the frontend last), with the R10 rollbacks as
the abort path. The employee-photo migration (`330000`, a proposal) is **not** part of this and needs its own rehearsal.

## 8. Run log (fill in during the rehearsal — every cell blank today)

| Step | Approved by / when | Ran (date, who) | Result | Evidence (log file, screenshot) |
|---|---|---|---|---|
| A1 scratch project created | | | | |
| R1 restore + marker | | | | |
| R2 copy sanity | | | | |
| R3 baseline check | | | | |
| R4 apply 230000 | | | | |
| R5 apply 240000, 250000 | | | | |
| R5b apply 260000 | | | | |
| R5c apply 270000 | | | | |
| R5d apply 280000 + hook check | | | | |
| R5d-http flagged token refused by PostgREST | | | | |
| R5e apply 290000 | | | | |
| R5f apply 300000 | | | | |
| R6 ACL audit | | | | |
| R7 86 checks (after 260000) | | | | |
| R7b 33 checks | | | | |
| R7c 46 checks (270000) | | | | |
| R7d 51 checks (280000) | | | | |
| R7e 31 checks (290000) | | | | |
| R7f 107 checks (300000) | | | | |
| R9c foundation flows | | | | |
| R8 deploy six functions (scratch) | | | | |
| R8b `app_metadata` merge validation | | | | |
| R9 flows F1–F11, F1d, F6c–F6i | | | | |
| R9b browser checklist (§1–§5) | | | | |
| R10 rollback round trip | | | | |
| R11 re-apply | | | | |
| R12 teardown | | | | |
