# C12 RLS + concurrency tests — real Postgres only

Implements the plan in `docs/mfin-playbook/reports/MFIN_C12_concurrency_rls_test_plan_2026-10-29.md`:
the two things PGlite structurally cannot prove (it is single-connection and in-memory, and it
never role-switches away from a superuser-equivalent connection), run instead against a **local**
Postgres with the real migrations applied.

## Status: BLOCKED — not run, not even syntax-checked against a live server

This session found **neither Docker nor the Supabase CLI installed**, and did not install either
(out of scope for this task; see `docs/wfo-specs/WFO-RULES.md` and the session's own instructions —
this requires the owner's go-ahead, not an unattended `brew install`). The scripts below are
written against the real function signatures in `supabase/ats-adoption/mfin_c12_01_recon_workflow_PROPOSED.sql`
and the real column names used elsewhere in this repo's own TEST/PROPOSED fixtures, but **nothing
in this directory has ever been executed**. Treat it as a first draft to run and fix, not a proven
suite.

Two separate installs are needed before anything here can run:

1. **A local Postgres runtime.** Either:
   ```sh
   brew install supabase/tap/supabase   # then: supabase start   (from the repo root)
   ```
   or, without the Supabase CLI, plain Docker Postgres with the real schema applied by hand:
   ```sh
   brew install --cask docker           # then start Docker Desktop, then:
   docker run --name mfin-rls-test -e POSTGRES_PASSWORD=postgres -p 55432:5432 -d postgres:15
   # then apply every file in supabase/migrations/, in filename order, with psql or any migration runner
   ```
   `supabase start` is strongly preferred: it applies every file in `supabase/migrations/` itself,
   in the right order, against a schema that already matches what PostgREST and `auth.*` expect
   (real `auth.uid()`, real `request.jwt.claims` handling) — the plain-Docker path leaves you to
   reproduce that by hand, including Supabase's `auth` schema.

2. **The `pg` npm package**, to hold two real, independently-controlled Postgres sessions (needed
   to actually observe one session blocking on another's lock, and to `SET ROLE` / set
   `request.jwt.claims` per session the way PostgREST does). It is **not** a project dependency —
   this repo's own `@supabase/supabase-js` talks to PostgREST over HTTP, which cannot hold a
   session open across two script steps or switch role mid-session. Per `docs/wfo-specs/WFO-RULES.md`
   ("Do not add npm dependencies without asking"), this needs the owner's explicit yes before
   `npm install --save-dev pg` is run. Until then these scripts cannot even be loaded.

## What's here

| File | Covers |
|---|---|
| `lib/local-db-guard.mjs` | The hard guard every script below calls first: refuses to run unless the connection's host is `localhost`/`127.0.0.1` **and** the database name does not match the production identifier. See "The guard" below. |
| `seed.sql` | Minimal local-only rows (two organizations, two users, one bank account/statement/reconciliation) the three scripts need. Run once per fresh local stack, as the `postgres` superuser. **Unverified** — the exact column lists for `admin.organization` / `admin.user_context` / `admin.user_role` have changed across this repo's history (see `supabase/migrations/20261007140000_uuid_native_access_management.sql` and later); re-check them against whatever migration is actually HEAD before running. |
| `01_rls_cross_org.mjs` | Org 999 cannot read or write org 221's `bank_reconciliation_prestart_item` row through RLS, authenticated as a real org-999 user (via `request.jwt.claims`, not a superuser bypass). |
| `02_concurrent_submit_version_race.mjs` | Two concurrent sessions call `fn_mfin_bank_recon_submit` on the *same* `DRAFT` reconciliation; exactly one succeeds, the other gets the version-mismatch error (`errcode 40001`, from `fn_mfin_bank_recon_lock`'s own `p_expected_version` check). |
| `03_concurrent_auto_match_no_double_confirm.mjs` | Two concurrent `fn_mfin_bank_recon_auto_match` calls on the same reconciliation never produce two `CONFIRMED` rows against the same GL line (the anomaly `uq_mfin_recon_match_gl_line_confirmed` exists to prevent) — confirmed by row count, not just absence of an error. |

## The guard

`lib/local-db-guard.mjs` exports `assertLocalOnly(connectionConfig)`, called before any script
opens a connection. It throws unless **both**:

- `host` is exactly `localhost` or `127.0.0.1` (not a hostname that merely *resolves* to one —
  deliberately strict, so an `/etc/hosts` alias for a real host doesn't slip through), and
- `database` is not `postgres` on the well-known production host/port combination, nor matches the
  production project ref `ftvphmlllttgtpmmgzvp` (from `docs/wfo-specs/WFO-RULES.md`) anywhere in the
  connection string.

Each script reads its connection settings from `PGHOST` / `PGPORT` / `PGDATABASE` / `PGUSER` /
`PGPASSWORD` (the standard `pg` / `psql` environment variables; `supabase start`'s defaults are
`127.0.0.1`, `54322`, `postgres`, `postgres`, `postgres`) or a `DATABASE_URL`, and refuses to
proceed if the guard throws — every script's first line of real work is calling the guard, not a
comment promising it will.

## Running, once both prerequisites are met

```sh
supabase start                                                    # once per machine/checkout
psql "$DATABASE_URL" -f supabase/local-rls-concurrency-tests/seed.sql
node supabase/local-rls-concurrency-tests/01_rls_cross_org.mjs
node supabase/local-rls-concurrency-tests/02_concurrent_submit_version_race.mjs
node supabase/local-rls-concurrency-tests/03_concurrent_auto_match_no_double_confirm.mjs
```

`scripts/mfin-release-readiness-check.mjs` probes for a local Postgres on `127.0.0.1:54322` (a
plain TCP connect, no query) and reports this suite as `N/A` when nothing is listening there,
rather than silently skipping it or reporting a false pass.


## 04_parallel_ar_invoice_numbers.mjs (MFin v2 Sprint 2)

50 sessions create a customer invoice at once; expects 50 distinct, consecutive numbers and no error. UNVERIFIED like the rest of this directory. Run `supabase/tests/mfin_sprint2_test.sql` first (it commits the SP2A fixture this script reads).
