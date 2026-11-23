/* global process, console, URL */
// Bug 3 — storage RLS for organization-logos / application-module-icons / application-interface-icons.
// PGlite run of supabase/ats-adoption/admin_02_media_bucket_policies_PROPOSED.sql against a
// database seeded to look like PRODUCTION TODAY: the narrower "authenticated can manage druthion
// branding assets" policy (application-logos / application-watermarks / country-flags only) and
// the blanket must_change_password_guard restrictive policy already exist; the three target
// buckets carry no policy of their own at all.
//
// admin.fn_can_access_organization(bigint) and admin.fn_is_confirmed_administrator() are STUBBED
// here reading session GUCs (test.caller_org / test.is_admin) — this file does not know, and does
// not need to know, their real bodies (recorded elsewhere as "never written down" — see the
// PROPOSED file's own comment). It only needs them to exist and return a boolean, which is all
// the new storage policies depend on.
//
// admin.fn_has_interface_privilege_in_org(bigint,text[],text) is NOT a guess, unlike the two
// above -- its real body is captured in 20260906150000_access_control_workspace.sql. The stub
// here (reading test.has_org_update) only reproduces its observable boolean behaviour for this
// one interface/privilege pair, which is all the policy under test calls it for.
//
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/admin_02_media_bucket_policies_pglite.mjs

import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const A = ROOT + 'supabase/ats-adoption/'
const FORWARD_SQL = fs.readFileSync(A + 'admin_02_media_bucket_policies_PROPOSED.sql', 'utf8')
const ROLLBACK_SQL = fs.readFileSync(A + 'rollbacks/admin_02_media_bucket_policies_PROPOSED_rollback.sql', 'utf8')

let failed = 0
const expect = (label, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`)
}
const expectDenied = async (label, fn) => {
  try {
    await fn()
    failed++
    console.log('✘', label, 'expected this to be denied by RLS, but it succeeded')
  } catch (err) {
    const denied = /row-level security|permission denied/i.test(String(err?.message ?? err))
    if (!denied) failed++
    console.log(denied ? '✔' : '✘', label, denied ? '' : `(unexpected error: ${err})`)
  }
}
const expectAllowed = async (label, fn) => {
  try {
    await fn()
    console.log('✔', label)
  } catch (err) {
    failed++
    console.log('✘', label, `(expected this to succeed: ${err})`)
  }
}

const db = new PGlite()
// hasOrgUpdate defaults to true: most tests below are about an editor who DOES hold
// hasPrivilege('ORGANIZATIONS', 'UPDATE') on their own org, same as before this file's revision --
// the new "member without the privilege" case passes false explicitly.
const asOrgEditor = (orgId, hasOrgUpdate = true) => db.exec(`
  select set_config('test.caller_org', '${orgId}', false);
  select set_config('test.is_admin', 'false', false);
  select set_config('test.has_org_update', '${hasOrgUpdate}', false);
  set role authenticated;
`)
const asAdmin = () => db.exec(`select set_config('test.is_admin', 'true', false); select set_config('test.caller_org', '', false); set role authenticated;`)
const asNobody = () => db.exec(`reset role; select set_config('test.caller_org', '', false); select set_config('test.is_admin', 'false', false); select set_config('test.has_org_update', 'false', false);`)

await db.exec(`
create role authenticated; create role anon; create role service_role;
create schema storage; create schema admin;

-- Minimal storage.* stand-in. Real column set is wider; only what the policies under test read.
create table storage.buckets (id text primary key, public boolean not null default false);
create table storage.objects (
  id bigint generated always as identity primary key,
  bucket_id text not null references storage.buckets(id),
  name text not null,
  owner uuid
);
alter table storage.objects enable row level security;

create or replace function storage.foldername(name text) returns text[]
  language sql immutable as $$
    select (string_to_array(name, '/'))[1 : greatest(array_length(string_to_array(name, '/'), 1) - 1, 0)];
  $$;

-- Session-GUC stubs. The real functions' bodies are live-only and deliberately not reproduced
-- here (see the PROPOSED file's own comment) — these only need to return the right boolean shape.
create or replace function admin.fn_can_access_organization(p_organization_id bigint) returns boolean
  language sql stable as $$
    select nullif(current_setting('test.caller_org', true), '') is not null
       and nullif(current_setting('test.caller_org', true), '')::bigint = p_organization_id;
  $$;
create or replace function admin.fn_is_confirmed_administrator() returns boolean
  language sql stable as $$
    select coalesce(nullif(current_setting('test.is_admin', true), ''), 'false')::boolean;
  $$;
create or replace function admin.fn_session_must_change_password() returns boolean
  language sql stable as $$
    select coalesce(nullif(current_setting('test.must_change_password', true), ''), 'false')::boolean;
  $$;

-- The preflight's "ORGANIZATIONS interface must be registered" check reads this table; the real
-- one has far more columns, only interface_code matters to anything this file exercises.
create table admin.application_interface (interface_code text primary key);
insert into admin.application_interface (interface_code) values ('ORGANIZATIONS');

create or replace function admin.fn_has_interface_privilege_in_org(p_organization_id bigint, p_interface_codes text[], p_privilege_code text default 'READ')
  returns boolean language sql stable as $$
    select 'ORGANIZATIONS' = any(p_interface_codes)
       and p_privilege_code = 'UPDATE'
       and nullif(current_setting('test.caller_org', true), '') is not null
       and nullif(current_setting('test.caller_org', true), '')::bigint = p_organization_id
       and coalesce(nullif(current_setting('test.has_org_update', true), ''), 'false')::boolean;
  $$;

grant usage on schema storage to authenticated, anon;
grant usage on schema admin to authenticated, anon;
grant select, insert, update, delete on storage.objects to authenticated;
grant select on storage.objects to anon;
grant select on admin.application_interface to authenticated;

insert into storage.buckets (id, public) values
  ('application-logos', true), ('application-watermarks', true), ('country-flags', true),
  ('organization-logos', true), ('application-module-icons', true), ('application-interface-icons', true);

-- Production today: the narrower branding policy (20260904120000), untouched by 20260906160000's
-- never-applied widening, plus the blanket password-change guard (20260930280000).
create policy "authenticated can manage druthion branding assets"
  on storage.objects for all to authenticated
  using (bucket_id in ('application-logos', 'application-watermarks', 'country-flags'))
  with check (bucket_id in ('application-logos', 'application-watermarks', 'country-flags'));

create policy must_change_password_guard on storage.objects as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true)
  with check ((select admin.fn_session_must_change_password()) is not true);
`)

// ── Before the fix: an org editor cannot touch organization-logos at all (the bug). ───────────
await asOrgEditor(221)
await expectDenied('before fix: org 221 editor cannot upload to organization-logos/221/', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('organization-logos', '221/logo.png')`))

// ── Apply the proposed file. ────────────────────────────────────────────────────────────────
await asNobody()
await db.exec(FORWARD_SQL)

{
  const rows = (await db.query(`select policyname from pg_policies where schemaname = 'storage' and tablename = 'objects' order by policyname`)).rows
  expect('exactly the expected policy set exists after applying', rows.map((r) => r.policyname).sort(), [
    'authenticated can manage druthion branding assets',
    'confirmed administrator manages module and interface icons',
    'must_change_password_guard',
    'org editor manages own organization logo',
    'organization logos are publicly viewable',
  ])
}

// ── A member of org 221 WITHOUT the ORGANIZATIONS/UPDATE privilege is denied, even in their own
//    org's folder -- fn_can_access_organization alone (member access) is not enough; this is the
//    whole point of Fix C's tightening. ──────────────────────────────────────────────────────
await asOrgEditor(221, false)
await expectDenied('org 221 member without ORGANIZATIONS/UPDATE is denied, even in their own folder', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('organization-logos', '221/logo.png')`))

// ── An org editor who DOES hold ORGANIZATIONS/UPDATE can upload into their own org's folder. ──
await asOrgEditor(221, true)
await expectAllowed('org 221 editor with ORGANIZATIONS/UPDATE can upload into organization-logos/221/', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('organization-logos', '221/logo.png')`))

// ── ...and is denied for another org's folder, even holding the privilege in their own org. ───
await expectDenied('org 221 editor is denied for organization-logos/999/', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('organization-logos', '999/logo.png')`))

// ── ...and is denied for the icon buckets (not an administrator). ──────────────────────────
await expectDenied('org 221 editor is denied for application-module-icons', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('application-module-icons', 'wallet.svg')`))
await expectDenied('org 221 editor is denied for application-interface-icons', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('application-interface-icons', 'receipt.svg')`))

// ── A platform administrator can do all of it. ──────────────────────────────────────────────
await asAdmin()
await expectAllowed('administrator can upload into ANY organization-logos folder', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('organization-logos', '999/logo.png')`))
await expectAllowed('administrator can upload application-module-icons', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('application-module-icons', 'wallet.svg')`))
await expectAllowed('administrator can upload application-interface-icons', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('application-interface-icons', 'receipt.svg')`))

// ── organization-logos SELECT is public, even with no org/admin context at all. ─────────────
await asNobody()
await db.exec(`set role anon;`)
await expectAllowed('anon can select from organization-logos (public bucket)', () =>
  db.query(`select 1 from storage.objects where bucket_id = 'organization-logos' limit 1`))
await db.exec(`reset role;`)

// ── The must_change_password_guard still blocks everything, even an org editor in their own
//    folder — this file must never weaken that restrictive policy. ─────────────────────────
await asOrgEditor(221)
await db.exec(`select set_config('test.must_change_password', 'true', false);`)
await expectDenied('must_change_password_guard still blocks an org editor mid-password-reset', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('organization-logos', '221/logo2.png')`))
await db.exec(`select set_config('test.must_change_password', 'false', false);`)

// ── The branding-only buckets are completely untouched — same policy, same bucket list. ────
await asNobody()
{
  const row = (await db.query(`select qual from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'authenticated can manage druthion branding assets'`)).rows[0]
  expect('the original branding policy\'s USING clause is unchanged', row.qual, "(bucket_id = ANY (ARRAY['application-logos'::text, 'application-watermarks'::text, 'country-flags'::text]))")
}

// ── Re-running the forward file is refused by its own preflight (named policies already exist). ─
{
  let threw = false
  try {
    await db.exec(FORWARD_SQL)
  } catch {
    threw = true
    // The preflight's `raise exception` aborts the forward file's own `begin;...commit;`
    // transaction server-side; PGlite needs an explicit rollback before this connection can run
    // anything else.
    await db.exec('rollback;').catch(() => {})
  }
  expect('re-applying the forward file is refused (preflight)', threw, true)
}

// ── Rollback restores the pre-fix state: the three new policies are gone, nothing else moved. ──
await db.exec(ROLLBACK_SQL)
{
  const rows = (await db.query(`select policyname from pg_policies where schemaname = 'storage' and tablename = 'objects' order by policyname`)).rows
  expect('rollback leaves exactly the pre-fix policy set', rows.map((r) => r.policyname).sort(), [
    'authenticated can manage druthion branding assets',
    'must_change_password_guard',
  ])
}
await asOrgEditor(221)
await expectDenied('after rollback: org 221 editor can no longer upload to organization-logos', () =>
  db.query(`insert into storage.objects (bucket_id, name) values ('organization-logos', '221/logo3.png')`))

console.log(failed === 0 ? 'ALL PASSED' : `${failed} FAILED`)
process.exit(failed === 0 ? 0 : 1)
