/* global process, console, URL */
// Local PGlite test for 20261113110000_organization_logo_setter (PROPOSED, VERIFY, rollback). The live organization_update policy and
// admin.fn_can_update_organization are copied here verbatim (captured 13 Nov 2026), so the test first REPRODUCES the defect -- a tenant's
// own organization admin cannot write the logo with a plain UPDATE -- and then proves the new function lets exactly the people the storage
// policy lets upload the file record it, and nobody else. Auth and the privilege resolver are small stand-ins. NOT run against a live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/organization_logo_setter_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const read = (f) => fs.readFileSync(A + f, 'utf8')
const FILE = read('20261113110000_organization_logo_setter_PROPOSED.sql')
const RB = read('rollbacks/20261113110000_organization_logo_setter_PROPOSED_rollback.sql')
const VERIFY = read('20261113110000_organization_logo_setter_VERIFY.sql')

let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }

const TENANT_ADMIN = '00000000-0000-0000-0000-0000000000aa' // ORGANIZATIONS UPDATE in 221 only
const READER = '00000000-0000-0000-0000-0000000000bb'       // access to 221, no UPDATE
const ROOT = '00000000-0000-0000-0000-0000000000cc'         // confirmed platform administrator
const OTHER = '00000000-0000-0000-0000-0000000000dd'        // ORGANIZATIONS UPDATE in 230 only

const db = new PGlite()
await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema auth; create schema storage; create schema supabase_migrations;
create table supabase_migrations.schema_migrations (version text primary key, name text);
create table admin.session (k text primary key, v text);
insert into admin.session values ('uid', ''), ('pwd', 'no');
create function auth.uid() returns uuid language sql stable as $$ select nullif(v, '')::uuid from admin.session where k = 'uid' $$;
create function admin.fn_auth_user_is_active(uuid) returns boolean language sql stable as $$ select $1 is not null $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select v = 'yes' from admin.session where k = 'pwd' $$;
create function admin.fn_is_confirmed_administrator() returns boolean language sql stable as $$ select auth.uid() = '${ROOT}'::uuid $$;
create table admin.access_stub (uid uuid, org bigint);
create function admin.fn_can_access_organization(bigint) returns boolean language sql stable security definer as $$
  select admin.fn_is_confirmed_administrator() or exists (select 1 from admin.access_stub a where a.uid = auth.uid() and a.org = $1) $$;
create table admin.grant_stub (org bigint, uid uuid, code text, priv text);
create function admin.fn_has_interface_privilege_in_org(p_org bigint, p_codes text[], p_priv text default 'READ') returns boolean language sql stable security definer as $$
  select exists (select 1 from admin.grant_stub g where g.org = p_org and g.uid = auth.uid() and g.code = any (p_codes) and g.priv = p_priv) $$;
-- 1 = platform provider (root); 221 = a tenant under it (Zappos (Test)); 230 = another tenant; 240 = a unit inside 221.
create table admin.organization (organization_id bigint primary key, parent_organization_id bigint, organization_name text, status boolean default true, logo_path text, logo_updated_at timestamptz);
insert into admin.organization (organization_id, parent_organization_id, organization_name) values (1, null, 'Provider'), (221, 1, 'Zappos (Test)'), (230, 1, 'Amazon'), (240, 221, 'Zappos India');
insert into admin.access_stub values ('${TENANT_ADMIN}', 221), ('${TENANT_ADMIN}', 240), ('${READER}', 221), ('${OTHER}', 230);
insert into admin.grant_stub values (221, '${TENANT_ADMIN}', 'ORGANIZATIONS', 'UPDATE'), (240, '${TENANT_ADMIN}', 'ORGANIZATIONS', 'UPDATE'), (221, '${READER}', 'ORGANIZATIONS', 'READ'), (230, '${OTHER}', 'ORGANIZATIONS', 'UPDATE');
-- The live helper, verbatim.
CREATE OR REPLACE FUNCTION admin.fn_can_update_organization(p_organization_id bigint, p_new_parent_organization_id bigint) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'admin', 'pg_temp' AS $function$
    SELECT CASE
            WHEN admin.fn_is_confirmed_administrator() THEN true
            WHEN NOT (admin.fn_can_access_organization(p_organization_id) AND admin.fn_has_interface_privilege_in_org(p_organization_id, ARRAY['ORGANIZATIONS'], 'UPDATE')) THEN false
            WHEN EXISTS (SELECT 1 FROM admin.organization o WHERE o.organization_id = p_organization_id AND o.parent_organization_id IS NULL) THEN p_new_parent_organization_id IS NULL
            WHEN p_new_parent_organization_id IS NULL THEN false
            WHEN p_new_parent_organization_id = p_organization_id THEN false
            ELSE admin.fn_can_access_organization(p_new_parent_organization_id) AND admin.fn_has_interface_privilege_in_org(p_new_parent_organization_id, ARRAY['ORGANIZATIONS'], 'UPDATE')
        END;
$function$;
alter table admin.organization enable row level security;
create policy organization_select on admin.organization for select to authenticated using (admin.fn_can_access_organization(organization_id));
create policy organization_update on admin.organization for update to authenticated
  using (admin.fn_can_access_organization(organization_id) and (admin.fn_is_confirmed_administrator() or admin.fn_has_interface_privilege_in_org(organization_id, array['ORGANIZATIONS'], 'UPDATE')))
  with check (admin.fn_can_update_organization(organization_id, parent_organization_id));
grant usage on schema admin, auth to authenticated, anon;
grant select, update on admin.organization to authenticated;
grant select on admin.session to authenticated;
grant execute on all functions in schema admin, auth to authenticated;
create table storage.objects (bucket_id text, name text, primary key (bucket_id, name));
insert into storage.objects values ('organization-logos', '221/logo.png'), ('organization-logos', '240/logo.png'), ('organization-logos', '230/logo.png'), ('other-bucket', '221/x.png');
`)

const as = async (uid) => { await db.exec(`update admin.session set v = '${uid}' where k = 'uid'`) }
async function call(sql) {
  try {
    await db.exec('set role authenticated')
    const r = await db.query(sql)
    return r.rows[0] ? Object.values(r.rows[0])[0] : null
  } catch (e) { return { code: e.code, message: e.message } } finally { await db.exec('reset role') }
}
const logo = async (id) => (await db.query(`select logo_path, logo_updated_at is not null as stamped from admin.organization where organization_id = ${id}`)).rows[0]

// ── the defect, reproduced ─────────────────────────────────────────────────────────────────────
await as(TENANT_ADMIN)
let r = await call(`update admin.organization set logo_path = '221/logo.png', logo_updated_at = now() where organization_id = 221`)
expect('BEFORE: a tenant admin\'s plain UPDATE of their own tenant is refused by the policy', [r?.code, /row-level security/.test(r?.message ?? '')], ['42501', true])
r = await call(`update admin.organization set logo_path = '240/logo.png' where organization_id = 240`)
expect('BEFORE: the same admin CAN update a unit inside the tenant (its parent is the tenant)', r, null)
await db.exec(`update admin.organization set logo_path = null where organization_id = 240`)

await db.exec(FILE)
expect('ledger row written', (await db.query(`select name from supabase_migrations.schema_migrations where version = '20261113110000'`)).rows, [{ name: 'organization_logo_setter' }])
const again = await db.exec(FILE).then(() => 'ran', async (e) => { await db.exec('rollback'); return e.message })
expect('applying twice is refused', /already applied/.test(again), true)

// ── the fix ──────────────────────────────────────────────────────────────────────────────────
r = await call(`select admin.fn_set_organization_logo(221, '221/logo.png')`)
expect('AFTER: the tenant admin sets their own tenant\'s logo', [r.organization_id, r.logo_path, r.logo_updated_at !== null], [221, '221/logo.png', true])
expect('the record has the path and a fresh timestamp', await logo(221), { logo_path: '221/logo.png', stamped: true })
r = await call(`select admin.fn_set_organization_logo(240, '240/logo.png')`)
expect('and a unit inside the tenant', r.logo_path, '240/logo.png')
r = await call(`select admin.fn_set_organization_logo(221, null)`)
expect('null removes the logo, and the timestamp', [r.logo_path, await logo(221)], [null, { logo_path: null, stamped: false }])

r = await call(`select admin.fn_set_organization_logo(221, '230/logo.png')`)
expect('another organization\'s folder is refused', [r.code, /own folder/.test(r.message)], ['23514', true])
r = await call(`select admin.fn_set_organization_logo(221, '221/sub/logo.png')`)
expect('a nested path is refused', r.code, '23514')
r = await call(`select admin.fn_set_organization_logo(221, '221/missing.png')`)
expect('a file that is not in the bucket is refused', [r.code, r.message], ['23514', 'The logo file was not found. Upload it again.'])
r = await call(`select admin.fn_set_organization_logo(221, '221/x.png')`)
expect('a file in another bucket does not count', r.code, '23514')
r = await call(`select admin.fn_set_organization_logo(230, '230/logo.png')`)
expect('another tenant is refused', [r.code, r.message], ['42501', 'You do not have permission to change this organization\'s logo.'])
r = await call(`select admin.fn_set_organization_logo(999, null)`)
expect('an unknown organization is refused', r.code, 'P0002')

await as(READER)
r = await call(`select admin.fn_set_organization_logo(221, '221/logo.png')`)
expect('READ without UPDATE is refused', r.code, '42501')
await as(OTHER)
r = await call(`select admin.fn_set_organization_logo(221, '221/logo.png')`)
expect('an admin of another tenant is refused', r.code, '42501')
await as(ROOT)
r = await call(`select admin.fn_set_organization_logo(230, '230/logo.png')`)
expect('a confirmed platform administrator may set any organization\'s logo', r.logo_path, '230/logo.png')
await as('')
r = await call(`select admin.fn_set_organization_logo(221, '221/logo.png')`)
expect('no session is refused', r.code, '28000')
await as(TENANT_ADMIN)
await db.exec(`update admin.session set v = 'yes' where k = 'pwd'`)
r = await call(`select admin.fn_set_organization_logo(221, '221/logo.png')`)
expect('a session that must change its password is refused', r.code, '28000')
await db.exec(`update admin.session set v = 'no' where k = 'pwd'`)

const before = (await db.query(`select organization_id, parent_organization_id, status, organization_name from admin.organization order by 1`)).rows
await call(`select admin.fn_set_organization_logo(221, '221/logo.png')`)
expect('nothing but the logo changes', (await db.query(`select organization_id, parent_organization_id, status, organization_name from admin.organization order by 1`)).rows, before)

const v = (await db.query(VERIFY)).rows[0]
expect('VERIFY', [v.ledger_row, v.security_definer, v.authenticated_exec, v.no_anon_exec, Number(v.logos_set)], [true, true, true, true, 3])

await db.exec(RB)
expect('rollback removes the function and the ledger row; logos stay', [(await db.query(`select to_regprocedure('admin.fn_set_organization_logo(bigint,text)') f`)).rows[0].f, (await db.query(`select count(*)::int n from supabase_migrations.schema_migrations`)).rows[0].n, (await logo(221)).logo_path], [null, 0, '221/logo.png'])
const rbAgain = await db.exec(RB).then(() => 'ran', async (e) => { await db.exec('rollback'); return e.message })
expect('rollback twice is refused', /never applied/.test(rbAgain), true)
await db.exec(FILE)
expect('re-applies cleanly', (await db.query(`select count(*)::int n from supabase_migrations.schema_migrations where version = '20261113110000'`)).rows[0].n, 1)

console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)
