/* global process, console */
// P06 — PGlite harness run of supabase/ats-adoption/mfin_p06_bank_recon_e2e_TEST.sql.
//
// The harness itself is NOT in this repository (it was built in an earlier session's scratch folder). Point
// HARNESS at that folder — the one holding base11.mjs, mock11.sql, z221real.sql and node_modules/@electric-sql —
// and run from inside it:
//   cd "$HARNESS" && node <repo>/supabase/ats-adoption/tests/p06_bank_recon_e2e_pglite.mjs [variant]
// Variants: full (default) | no-auditor | mut-line-lock | mut-gl-index. The last two must FAIL checks 8 and 3.
// Stack: base11 (mock11 + P7A, C8, C11, C11b, C12, C12b), then Zappos 221 (z221real + C8z + C8z-02), Riley as
// MFIN_ADMIN, Priya as CONTROLLER, an AUDITOR-only user, a no-role member and an org-180 ACCOUNTANT.
// The harness has no fn_mfin_import_bank_statement body, so it runs the TEST with statement_source=DIRECT and
// check 1 is reported under notRun — check 1 is proven only by the production run.
const HARNESS = process.env.HARNESS || process.cwd()
const { rd, FILES, fresh } = await import(HARNESS + '/base11.mjs')
const TEST = '/Users/udaydwibhashyam/code/MFIN-Reconciliation/supabase/ats-adoption/mfin_p06_bank_recon_e2e_TEST.sql'
const RECON = `(select interface_id from admin.application_interface where interface_code = 'MFIN_ACC_BANK_RECON')`
const assign = (uid, org, role) => `insert into admin.user_role select '${uid}', ${org}, role_id, true, ${RECON} from admin.role where role_code = '${role}';`
const user = (uid, org, email) => `insert into auth.users (id, email) values ('${uid}', ${email ? `'${email}'` : 'null'}) on conflict do nothing; insert into admin.user_context values ('${uid}', ${org}) on conflict (auth_user_id) do update set active_organization_id = ${org};`
const PRIYA = '66666666-6666-6666-6666-666666666666', AUD = '77777777-7777-7777-7777-777777777777', NOROLE = '88888888-8888-8888-8888-888888888888', OUT = '99999999-9999-9999-9999-999999999999'
const variant = process.argv[2] || 'full'
const strip = f => rd(f).split('\ncommit;')[0].replace(/^begin;/m, '') + ';'
let setup = rd(HARNESS + '/z221real.sql').split('\n').filter(l => !l.includes('admin.app_user')).join('\n') + "insert into mfin.accounting_period values ('f2210000-0000-0000-0000-000000000004', 'f2210000-0000-0000-0000-000000000002', 'OPEN', '2026-01-01', '2026-01-31');" + strip(FILES.c8z) + strip(FILES.ob221) + assign('7529aa5b-51d7-46d1-9c82-f226f33fd72a', 221, 'MFIN_ADMIN')
  + user(PRIYA, 221, 'priya.sharma@amazon.com') + assign(PRIYA, 221, 'CONTROLLER')
if (variant !== 'no-auditor') setup += user(AUD, 221) + assign(AUD, 221, 'AUDITOR')
setup += user(NOROLE, 221) + user(OUT, 180) + assign(OUT, 180, 'ACCOUNTANT')
const db = await fresh(['c7', 'c8', 'c11', 'c11b', 'c12', 'c12b'])
try { await db.exec(setup) } catch (e) { console.log('SETUP FAILED:', e.message); process.exit(1) }
if (variant === 'mut-line-lock') await db.exec('drop trigger trg_mfin_guard_bank_statement_line_locked on mfin.bank_statement_line')
if (variant === 'mut-gl-index') await db.exec('drop index mfin.uq_mfin_recon_match_gl_line_confirmed')
const before = (await db.query('select (select count(*) from mfin.bank_reconciliation)::int r, (select count(*) from mfin.journal_entry)::int j')).rows[0]
let sql = rd(TEST).replace("select set_config('p06.statement_source', 'FUNCTION', true);", "select set_config('p06.statement_source', 'DIRECT', true);")
try { await db.exec(sql); console.log('NO EXCEPTION?!') }
catch (e) { console.log(process.env.SHORT ? e.message.split('REPORT:')[0].slice(0, 400) + (e.message.includes('notRun') ? ' notRun=' + JSON.stringify(JSON.parse(e.message.split('REPORT:')[1]).notRun) : '') : e.message.slice(0, 6000)); if (e.where) console.log('WHERE:', e.where); if (e.position) console.log('AT:', JSON.stringify(sql.slice(Math.max(0, +e.position - 300), +e.position + 80))); if (e.internalQuery) console.log('IQ:', e.internalQuery.slice(Math.max(0, +e.internalPosition - 300), +e.internalPosition + 80)) }
await db.exec('rollback').catch(() => {})
const after = (await db.query('select (select count(*) from mfin.bank_reconciliation)::int r, (select count(*) from mfin.journal_entry)::int j')).rows[0]
console.log('saved before/after:', JSON.stringify(before), JSON.stringify(after))
