/* global process, console */
// LOCAL ONLY. Runs SQL files in order against a throwaway local Postgres on 127.0.0.1:54329 (drops and recreates database payroll_test).
// Needs the `pg` package; it is NOT a dependency of this repo. Used in the build session from a scratch folder:
//   npm i pg embedded-postgres   (embedded-postgres supplies initdb / pg_ctl / postgres binaries; start one on port 54329 with trust auth)
//   SHOW=1 node local_run.mjs <files...>      (SHOW=1 prints SELECT results)
// See README-local.md for the file order.
import pg from 'pg'
import { readFileSync } from 'node:fs'
const [, , ...files] = process.argv
const admin = new pg.Client({ host: '127.0.0.1', port: 54329, user: 'postgres', database: 'postgres' })
await admin.connect()
await admin.query('drop database if exists payroll_test with (force)')
await admin.query('create database payroll_test')
await admin.end()
const c = new pg.Client({ host: '127.0.0.1', port: 54329, user: 'postgres', database: 'payroll_test' })
c.on('notice', (n) => console.log('  notice:', n.message))
await c.connect()
let failed = false
for (const f of files) {
  try { let r = await c.query(readFileSync(f, 'utf8')); console.log('OK   ', f.split('/').pop()); if (process.env.SHOW) for (const x of [].concat(r)) if (x.rows && x.rows.length && x.command === 'SELECT') console.table(x.rows.slice(0, 20)) }
  catch (e) { failed = true; console.log('FAIL ', f.split('/').pop(), '->', e.message, e.where ? '\n      where: ' + e.where.split('\n')[0] : ''); break }
}
await c.end()
process.exit(failed ? 1 : 0)
