import fs from 'node:fs';
/* global process, console, URL */
// Local PGlite test for admin_03_integrations_PROPOSED.sql, its rollback, VERIFY and grants REVIEW files,
// on a STAND-IN schema (not the live database). Supabase Vault is replaced by a stand-in with the same
// function signatures (vault.create_secret / update_secret / decrypted_secrets); it stores text as is.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/admin_03_integrations_pglite.mjs
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js');
const REPO = decodeURIComponent(new URL('../', import.meta.url).pathname);
const rd = (f) => fs.readFileSync(`${REPO}/${f}`, 'utf8');
const FILE = rd('admin_03_integrations_PROPOSED.sql');
const ROLL = rd('rollbacks/admin_03_integrations_PROPOSED_rollback.sql');
const VERI = rd('admin_03_integrations_VERIFY.sql');
const GRANTS = rd('admin_03_integrations_grants_REVIEW.sql');
const FILE4 = rd('admin_04_integrations_outlook_twilio_PROPOSED.sql');
const ROLL4 = rd('rollbacks/admin_04_integrations_outlook_twilio_PROPOSED_rollback.sql');

const USER = '11111111-1111-4111-8111-111111111111';
let pass = 0, fail = 0;
const ok = (name, cond, extra = '') => { if (cond) { pass++; console.log('PASS', name); } else { fail++; console.log('FAIL', name, extra); } };
const q = async (db, sql) => (await db.query(sql)).rows;
const err = async (db, sql) => { try { await db.exec(sql); return null; } catch (e) { try { await db.exec('rollback'); } catch { /* none open */ } return e; } };
const asRole = async (db, role, sql) => err(db, `set role ${role}; ${sql}; reset role;`).then(async (e) => { await db.exec('reset role'); return e; });

async function fresh({ vault = true } = {}) {
  const db = new PGlite();
  await db.exec(`
    create role anon; create role authenticated; create role service_role;
    create schema admin; create schema auth;
    grant usage on schema admin to anon, authenticated, service_role;
    create table admin.organization (organization_id bigint primary key);
    insert into admin.organization values (178), (179);
    create table admin.application (application_id bigint primary key, application_code text, status boolean);
    insert into admin.application values (2, 'ROOT', true), (4, 'MFIN', true);
    create table admin.application_module (module_id bigint primary key, application_id bigint, module_code text, status boolean);
    insert into admin.application_module values (2, 2, 'ADMIN', true), (40, 4, 'MFIN_ADMIN', true);
    create table admin.application_interface (
      interface_id bigserial primary key, application_id bigint, module_id bigint, parent_interface_id bigint,
      interface_code text, interface_name text, interface_description text, interface_type text, route text,
      component_key text, is_navigable boolean default true, display_order int default 0, status boolean default true);
    insert into admin.application_interface (application_id, module_id, interface_code, interface_name, route, component_key, display_order)
      values (2, 2, 'LOCATIONS', 'Locations', '/admin/locations', 'admin.locations', 70), (2, 2, 'ROLES', 'Roles', null, null, 80);
    create table admin.role (role_id bigint primary key, role_code text, status boolean);
    insert into admin.role values (1, 'ADMIN', true), (13, 'ORG_ADMIN', true);
    create table admin.privilege (privilege_id bigint primary key, privilege_code text);
    insert into admin.privilege values (1,'CREATE'),(2,'READ'),(3,'UPDATE'),(4,'DELETE'),(5,'FULL_ACCESS'),(6,'APPROVE');
    create table admin.role_interface_privilege (role_id bigint, interface_id bigint references admin.application_interface, privilege_id bigint, effect text, status boolean);
    create table admin.user_role (user_role_id bigserial primary key, interface_id bigint references admin.application_interface);
    -- The privilege oracle: 'yes' unless the test says otherwise; records what it was asked.
    create table admin.oracle_calls (org bigint, codes text[], priv text);
    grant insert on admin.oracle_calls to authenticated;
    create function admin.fn_has_interface_privilege_in_org(p_org bigint, p_codes text[], p_priv text) returns boolean
      language plpgsql security definer as $$ begin
        insert into admin.oracle_calls values (p_org, p_codes, p_priv);
        return coalesce(current_setting('test.priv', true), 'yes') = 'yes' and p_org = 178; end $$;
    grant execute on function admin.fn_has_interface_privilege_in_org(bigint, text[], text) to authenticated;
  `);
  if (vault) {
    await db.exec(`
      create schema vault;
      -- STAND-IN for Supabase Vault: same signatures, no encryption.
      create table vault.secrets (id uuid primary key default gen_random_uuid(), name text unique, description text, secret text,
                                  key_id uuid, nonce bytea, created_at timestamptz default now(), updated_at timestamptz default now());
      create view vault.decrypted_secrets as select id, name, description, secret, secret as decrypted_secret, key_id, nonce, created_at, updated_at from vault.secrets;
      create function vault.create_secret(new_secret text, new_name text default null, new_description text default '', new_key_id uuid default null)
        returns uuid language sql as $$ insert into vault.secrets (secret, name, description) values (new_secret, new_name, new_description) returning id $$;
      create function vault.update_secret(secret_id uuid, new_secret text default null, new_name text default null, new_description text default null, new_key_id uuid default null)
        returns void language sql as $$ update vault.secrets set secret = coalesce(new_secret, secret), updated_at = now() where id = secret_id $$;
      revoke all on schema vault from public;
    `);
    // PGlite cannot install supabase_vault. A catalog row with that name stands in for it, so the
    // preflight's extension check sees what it would see on Supabase.
    await db.exec(`insert into pg_catalog.pg_extension (oid, extname, extowner, extnamespace, extrelocatable, extversion)
                   values (999001, 'supabase_vault', 10, (select oid from pg_namespace where nspname = 'vault'), false, '0.3.1');`);
  }
  return db;
}

// ── 1. preflight ────────────────────────────────────────────────────────────────────────
{
  const db = await fresh({ vault: false });
  const e = await err(db, FILE);
  ok('preflight refuses without Vault', e && /vault_missing|supabase_vault/.test(e.message + (e.hint || '')), e?.message);
  ok('…and changes nothing', (await q(db, `select count(*)::int n from admin.application_interface where interface_code='INTEGRATIONS'`))[0].n === 0);
}

const db = await fresh();
{
  const e = await err(db, FILE);
  ok('the forward file applies', e === null, e?.message);
  const [row] = await q(db, `select route, component_key, is_navigable, display_order, interface_type from admin.application_interface where interface_code='INTEGRATIONS'`);
  ok('INTEGRATIONS registered as a navigable page at 75', row && row.route === '/admin/integrations' && row.component_key === 'admin.integrations' && row.is_navigable && row.display_order === 75 && row.interface_type === 'PAGE', JSON.stringify(row));
  ok('no grants were made', (await q(db, `select count(*)::int n from admin.role_interface_privilege`))[0].n === 0);
  const again = await err(db, FILE);
  ok('a re-run stops at the preflight', again && /already/.test(again.message), again?.message);
}

// ── 2. the closed tables and service-only functions ────────────────────────────────────
{
  ok('authenticated cannot read connections', !!(await asRole(db, 'authenticated', 'select * from admin.organization_integration')));
  ok('authenticated cannot read OAuth state', !!(await asRole(db, 'authenticated', 'select * from admin.integration_oauth_state')));
  ok('anon cannot read connections', !!(await asRole(db, 'anon', 'select * from admin.organization_integration')));
  for (const call of [
    `select admin.fn_integration_store(178,'STRIPE','{}'::jsonb,'sk_test_x','…x',null,true,'ok')`,
    `select admin.fn_integration_secret(178,'STRIPE')`,
    `select admin.fn_integration_record_check(178,'STRIPE',true,'ok','{}'::jsonb)`,
    `select admin.fn_integration_remove(178,'STRIPE')`,
    `select admin.fn_integration_oauth_begin('${'a'.repeat(64)}',178,'GOOGLE','${USER}','${'v'.repeat(43)}','https://app.example.test')`,
    `select admin.fn_integration_oauth_take('${'a'.repeat(64)}')`,
  ]) {
    const e = await asRole(db, 'authenticated', call);
    ok(`authenticated cannot call ${call.match(/fn_integration_\w+/)[0]}`, e && /permission denied/.test(e.message), e?.message);
  }
}

// ── 3. storing, listing, rotating, removing ─────────────────────────────────────────────
{
  await db.exec(`set role service_role;
    select admin.fn_integration_store(178,'STRIPE','{"account_name":"Acme Ltd","livemode":false}'::jsonb,'sk_test_SECRET1','…ET1','${USER}',true,'Connected to Acme Ltd.');
    reset role;`);
  const [s] = await q(db, `select count(*)::int n, min(secret) s from vault.secrets`);
  ok('the key is stored in Vault', s.n === 1 && s.s === 'sk_test_SECRET1');
  const [row] = await q(db, `select status, secret_hint, secret_id is not null has_secret, connected_by::text by from admin.organization_integration where provider_code='STRIPE'`);
  ok('the connection row holds only the Vault id and a hint', row.status === 'CONNECTED' && row.secret_hint === '…ET1' && row.has_secret && row.by === USER);

  await db.exec(`set role authenticated;`);
  const listed = (await q(db, `select admin.fn_integration_list(178) j`))[0].j;
  await db.exec(`reset role;`);
  const text = JSON.stringify(listed);
  ok('a signed-in user with READ sees the connection', listed.length === 1 && listed[0].provider_code === 'STRIPE' && listed[0].config.account_name === 'Acme Ltd');
  ok('…and never the secret or its Vault id', !text.includes('sk_test_SECRET1') && !text.includes('secret_id'));
  const [call] = await q(db, `select org, codes, priv from admin.oracle_calls order by ctid desc limit 1`);
  ok('the list asked for READ on INTEGRATIONS in that organization', call.org === 178 && call.codes[0] === 'INTEGRATIONS' && call.priv === 'READ', JSON.stringify(call));

  const other = await err(db, `set role authenticated; select admin.fn_integration_list(179); reset role;`);
  await db.exec('reset role');
  ok('another organization is refused', other && /permission/.test(other.message), other?.message);
  const noPriv = await err(db, `set test.priv = 'no'; set role authenticated; select admin.fn_integration_list(178); reset role;`);
  await db.exec(`reset role; reset test.priv;`);
  ok('no READ is refused, not an empty list', noPriv && /permission/.test(noPriv.message), noPriv?.message);

  await db.exec(`set role service_role;
    select admin.fn_integration_store(178,'STRIPE','{"account_name":"Acme Ltd"}'::jsonb,'sk_test_SECRET2','…ET2','${USER}',true,'Connected.');
    reset role;`);
  const vs = await q(db, `select secret from vault.secrets`);
  ok('reconnecting rotates the same Vault secret', vs.length === 1 && vs[0].secret === 'sk_test_SECRET2');

  await db.exec(`set role service_role;`);
  const [sec] = await q(db, `select admin.fn_integration_secret(178,'STRIPE') s`);
  await db.exec(`reset role;`);
  ok('the service role can decrypt it for the Edge Function', sec.s === 'sk_test_SECRET2');

  await db.exec(`set role service_role;
    select admin.fn_integration_record_check(178,'STRIPE',false,'Stripe rejected this key.','{"checked":"yes"}'::jsonb);
    reset role;`);
  const [att] = await q(db, `select status, last_check_ok, config->>'checked' c, config->>'account_name' a from admin.organization_integration where provider_code='STRIPE'`);
  ok('a failed re-test marks it ATTENTION and keeps the config', att.status === 'ATTENTION' && att.last_check_ok === false && att.c === 'yes' && att.a === 'Acme Ltd');

  await db.exec(`set role service_role;
    select admin.fn_integration_store(178,'MAPBOX','{"public_token":"pk.abc"}'::jsonb,null,'…abc','${USER}',true,'Valid public token.');
    reset role;`);
  const [mb] = await q(db, `select secret_id is null no_secret from admin.organization_integration where provider_code='MAPBOX'`);
  ok('Mapbox is stored without a Vault secret', mb.no_secret);

  await db.exec(`set role service_role; select admin.fn_integration_remove(178,'STRIPE'); reset role;`);
  ok('disconnecting removes the row', (await q(db, `select count(*)::int n from admin.organization_integration where provider_code='STRIPE'`))[0].n === 0);
  ok('…and its Vault secret', (await q(db, `select count(*)::int n from vault.secrets`))[0].n === 0);

  await db.exec(`set role service_role;
    select admin.fn_integration_store(178,'GOOGLE','{"account_email":"ops@acme.test"}'::jsonb,'1//refresh','…esh','${USER}',true,'Connected.');
    reset role;`);
  await db.exec(`delete from admin.organization where organization_id = 178`);
  ok('deleting the organization removes its connections', (await q(db, `select count(*)::int n from admin.organization_integration`))[0].n === 0);
  ok('…and their Vault secrets', (await q(db, `select count(*)::int n from vault.secrets`))[0].n === 0);
  await db.exec(`insert into admin.organization values (178)`);
}

// ── 4. OAuth state: single use, ten minutes ─────────────────────────────────────────────
{
  const h = 'b'.repeat(64);
  await db.exec(`set role service_role;
    select admin.fn_integration_oauth_begin('${h}',178,'GOOGLE','${USER}','${'v'.repeat(43)}','https://app.example.test');
    reset role;`);
  await db.exec(`set role service_role;`);
  const first = (await q(db, `select admin.fn_integration_oauth_take('${h}') j`))[0].j;
  const second = (await q(db, `select admin.fn_integration_oauth_take('${h}') j`))[0].j;
  await db.exec(`reset role;`);
  ok('the callback can take a state once', first && first.organization_id === 178 && first.return_origin === 'https://app.example.test');
  ok('…and never twice', second === null);

  const h2 = 'c'.repeat(64);
  await db.exec(`set role service_role;
    select admin.fn_integration_oauth_begin('${h2}',178,'GOOGLE','${USER}','${'v'.repeat(43)}','https://app.example.test');
    reset role;
    update admin.integration_oauth_state set expires_at = now() - interval '1 minute' where state_hash = '${h2}';`);
  await db.exec(`set role service_role;`);
  const expired = (await q(db, `select admin.fn_integration_oauth_take('${h2}') j`))[0].j;
  await db.exec(`reset role;`);
  ok('an expired state is refused', expired === null);
  const badOrigin = await err(db, `set role service_role; select admin.fn_integration_oauth_begin('${'d'.repeat(64)}',178,'GOOGLE','${USER}','${'v'.repeat(43)}','https://evil.test/path?x'); reset role;`);
  await db.exec('reset role');
  ok('a return address that is not a bare origin is refused', !!badOrigin);
}

// ── 5. VERIFY, grants REVIEW, rollback ──────────────────────────────────────────────────
{
  const v = await err(db, VERI);
  ok('the VERIFY file runs', v === null, v?.message);
  const g = await err(db, GRANTS);
  ok('the grants REVIEW file applies', g === null, g?.message);
  const grants = await q(db, `select r.role_code, p.privilege_code from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.privilege p using (privilege_id) order by 1, 2`);
  ok('ORG_ADMIN gets CREATE/DELETE/READ/UPDATE and ADMIN FULL_ACCESS', JSON.stringify(grants.map((x) => x.role_code + ':' + x.privilege_code)) === JSON.stringify(['ADMIN:FULL_ACCESS', 'ORG_ADMIN:CREATE', 'ORG_ADMIN:DELETE', 'ORG_ADMIN:READ', 'ORG_ADMIN:UPDATE']), JSON.stringify(grants));
  const g2 = await err(db, GRANTS);
  ok('…and is idempotent', g2 === null && (await q(db, `select count(*)::int n from admin.role_interface_privilege`))[0].n === 5);

  await db.exec(`set role service_role;
    select admin.fn_integration_store(178,'STRIPE','{}'::jsonb,'sk_test_LEFT','…EFT','${USER}',true,'ok');
    reset role;`);
  const r = await err(db, ROLL);
  ok('the rollback applies', r === null, r?.message);
  ok('…removing the screen and its grants', (await q(db, `select count(*)::int n from admin.application_interface where interface_code='INTEGRATIONS'`))[0].n === 0 && (await q(db, `select count(*)::int n from admin.role_interface_privilege`))[0].n === 0);
  ok('…the tables', (await q(db, `select to_regclass('admin.organization_integration') t`))[0].t === null);
  ok('…and every integration secret in Vault', (await q(db, `select count(*)::int n from vault.secrets`))[0].n === 0);
  const again = await err(db, FILE);
  ok('the forward file applies again after the rollback', again === null, again?.message);
}

// ── 6. production's ORG_ADMIN auto-grant trigger (migration 20261031100000) ────────────
// On production, inserting an active interface immediately grants ORG_ADMIN FULL_ACCESS,
// PUBLISH, DOWNLOAD, IMPORT and EXPORT. admin_03's postcheck once demanded zero grants and
// aborted there; this stand-in trigger keeps that from slipping past the local test again.
{
  const pdb = await fresh();
  await pdb.exec(`
    insert into admin.privilege values (7,'PUBLISH'),(8,'DOWNLOAD'),(9,'IMPORT'),(10,'EXPORT');
    create function admin.fn_test_org_admin_autogrant() returns trigger language plpgsql as $$ begin
      insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
      select 13, new.interface_id, p.privilege_id, 'ALLOW', true from admin.privilege p
      where p.privilege_code in ('FULL_ACCESS','PUBLISH','DOWNLOAD','IMPORT','EXPORT');
      return null; end $$;
    create trigger trg_org_admin_access_on_interface after insert on admin.application_interface
      for each row when (new.status) execute function admin.fn_test_org_admin_autogrant();`);
  const e = await err(pdb, FILE);
  ok('with the auto-grant trigger: the forward file applies', e === null, e?.message);
  ok('…and ORG_ADMIN holds the 5 automatic rows', (await q(pdb, `select count(*)::int n from admin.role_interface_privilege where role_id = 13`))[0].n === 5);

  const sdb = await fresh();
  await sdb.exec(`
    create function admin.fn_test_bad_autogrant() returns trigger language plpgsql as $$ begin
      insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status) values (1, new.interface_id, 2, 'ALLOW', true);
      return null; end $$;
    create trigger trg_bad after insert on admin.application_interface for each row execute function admin.fn_test_bad_autogrant();`);
  const bad = await err(sdb, FILE);
  ok('a grant to any role but ORG_ADMIN still aborts the file', bad && /postcheck_grants|unexpected grant/.test(bad.message + (bad.hint || '')), bad?.message);
  ok('…and changes nothing', (await q(sdb, `select to_regclass('admin.organization_integration') t`))[0].t === null);
}

// ── 7. admin_04: Outlook, Twilio and secret rotation ────────────────────────────────────
{
  const e = await err(db, FILE4);
  ok('admin_04 applies on top of admin_03', e === null, e?.message);
  const again = await err(db, FILE4);
  ok('…a re-run stops at the preflight', again && /admin_04/.test(again.message), again?.message);

  await db.exec(`set role service_role;
    select admin.fn_integration_store(178,'TWILIO','{"account_sid":"AC0"}'::jsonb,'twilio-secret-1','…et-1','${USER}',true,'ok');
    select admin.fn_integration_store(178,'OUTLOOK','{"account_email":"ops@acme.test"}'::jsonb,'M.refresh-1',null,'${USER}',true,'ok');
    select admin.fn_integration_store(178,'MAPBOX','{"public_token":"pk.x.y"}'::jsonb,null,null,'${USER}',true,'ok');
    reset role;`);
  ok('OUTLOOK and TWILIO connections are accepted', (await q(db, `select count(*)::int n from admin.organization_integration where provider_code in ('OUTLOOK','TWILIO')`))[0].n === 2);
  const badProvider = await err(db, `set role service_role; select admin.fn_integration_store(178,'PAYPAL','{}'::jsonb,'x',null,null,true,'ok'); reset role;`);
  await db.exec('reset role');
  ok('an unknown provider is still refused', !!badProvider);

  const st = 'e'.repeat(64);
  const begun = await err(db, `set role service_role; select admin.fn_integration_oauth_begin('${st}',178,'OUTLOOK','${USER}','${'v'.repeat(43)}','https://app.example.test'); reset role;`);
  await db.exec('reset role');
  ok('an Outlook consent can begin', begun === null, begun?.message);
  const stripeState = await err(db, `set role service_role; select admin.fn_integration_oauth_begin('${'f'.repeat(64)}',178,'STRIPE','${USER}','${'v'.repeat(43)}','https://app.example.test'); reset role;`);
  await db.exec('reset role');
  ok('…but not one for a key-based provider', !!stripeState);

  const [before] = await q(db, `select secret_id from admin.organization_integration where provider_code='OUTLOOK'`);
  await db.exec(`set role service_role;`);
  const rotated = (await q(db, `select admin.fn_integration_rotate_secret(178,'OUTLOOK','M.refresh-2') r`))[0].r;
  const mapbox = (await q(db, `select admin.fn_integration_rotate_secret(178,'MAPBOX','x') r`))[0].r;
  const none = (await q(db, `select admin.fn_integration_rotate_secret(179,'OUTLOOK','x') r`))[0].r;
  const value = (await q(db, `select admin.fn_integration_secret(178,'OUTLOOK') s`))[0].s;
  await db.exec(`reset role;`);
  const [after] = await q(db, `select secret_id from admin.organization_integration where provider_code='OUTLOOK'`);
  ok('rotate: same Vault secret, new value', rotated === true && after.secret_id === before.secret_id && value === 'M.refresh-2');
  ok('rotate: nothing to rotate for Mapbox or a missing connection', mapbox === false && none === false);
  const asUser = await asRole(db, 'authenticated', `select admin.fn_integration_rotate_secret(178,'OUTLOOK','evil')`);
  ok('rotate: authenticated cannot call it', asUser && /permission denied/.test(asUser.message), asUser?.message);

  const refused = await err(db, ROLL4);
  ok('admin_04 rollback refuses while Outlook/Twilio connections exist', refused && /connections_exist|still exist/.test(refused.message + (refused.hint || '')), refused?.message);
  ok('…and changes nothing', (await q(db, `select to_regprocedure('admin.fn_integration_rotate_secret(bigint,text,text)') f`))[0].f !== null);

  await db.exec(`set role service_role; select admin.fn_integration_remove(178,'OUTLOOK'); select admin.fn_integration_remove(178,'TWILIO'); reset role;`);
  const r = await err(db, ROLL4);
  ok('admin_04 rollback applies once they are disconnected', r === null, r?.message);
  ok('…restoring the admin_03 provider lists', !!(await err(db, `set role service_role; select admin.fn_integration_store(178,'TWILIO','{}'::jsonb,'x',null,null,true,'ok'); reset role;`)));
  await db.exec('reset role');
  const re = await err(db, FILE4);
  ok('admin_04 applies again after its rollback', re === null, re?.message);
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
