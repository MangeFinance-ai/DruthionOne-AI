// The 50-parallel-creates scenario as a function, so the standalone script
// (04_parallel_ar_invoice_numbers.mjs, local databases only) and scripts/verify-sprint2.mjs (a SCRATCH database,
// behind its own guard) run exactly the same thing. This file opens connections only through the `Client` it is given and
// never decides WHICH database: the caller's guard does.
//
// ⚠️ UNVERIFIED until run against a real database with the Sprint 2 fixture (supabase/tests/mfin_sprint2_test.sql).

export const SP2_USER_A = 'dddddddd-0000-4000-8000-000000000001'
export const PARALLEL = 50

/**
 * Returns { ok, checks: [{label, ok, detail}] }. Throws only when the fixture is missing.
 * `config` is whatever `new Client(config)` takes.
 */
export async function runParallelArNumbers(Client, config, parallel = PARALLEL) {
  const checks = []
  const check = (label, got, want) => {
    const ok = JSON.stringify(got) === JSON.stringify(want)
    checks.push({ label, ok, detail: ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}` })
  }

  const owner = new Client(config)
  await owner.connect()
  const clients = []
  try {
    const { rows: [ids] } = await owner.query(`
      select le.id le, ab.id book, ap.id period,
             (select id from mfin.customer where customer_code = 'SP2-CUST' and organization_id = le.organization_id) cust,
             (select id from mfin.payment_term where organization_id = le.organization_id and term_code = 'NET30') term,
             (select id from mfin.project where organization_id = le.organization_id and project_code = 'GENERAL') proj,
             (select a.id from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
               where c.legal_entity_id = le.id and a.account_code = '4010') rev
      from admin.organization o
      join mfin.legal_entity le on le.organization_id = o.organization_id
      join mfin.accounting_book ab on ab.legal_entity_id = le.id
      join mfin.fiscal_calendar fc on fc.legal_entity_id = le.id join mfin.fiscal_year fy on fy.fiscal_calendar_id = fc.id
      join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and current_date between ap.start_date and ap.end_date
      where o.organization_code = 'SP2A' limit 1`)
    if (!ids || !ids.cust) throw new Error('Fixture missing: run supabase/tests/mfin_sprint2_test.sql on this database first.')

    for (let i = 0; i < parallel; i++) {
      const c = new Client(config)
      await c.connect()
      await c.query('set role authenticated')
      await c.query(`select set_config('request.jwt.claims', $1, false)`, [JSON.stringify({ sub: SP2_USER_A, role: 'authenticated' })])
      clients.push(c)
    }

    const today = new Date().toISOString().slice(0, 10)
    const header = {
      legalEntityId: ids.le, customerId: ids.cust, accountingBookId: ids.book, accountingPeriodId: ids.period,
      paymentTermId: ids.term, invoiceDate: today, dueDate: today,
    }
    const lines = [{ description: 'Parallel', quantity: 1, unitPrice: 1, projectId: ids.proj, revenueAccountId: ids.rev }]
    const results = await Promise.allSettled(clients.map((c) =>
      c.query('select mfin.fn_mfin_create_ar_invoice($1::jsonb, $2::jsonb) id', [JSON.stringify(header), JSON.stringify(lines)])))

    const errors = results.filter((r) => r.status === 'rejected').map((r) => String(r.reason?.message ?? r.reason))
    check(`${parallel} parallel creates, no error`, errors, [])
    const created = results.filter((r) => r.status === 'fulfilled').map((r) => r.value.rows[0].id)
    check(`${parallel} invoices were created`, created.length, parallel)

    const { rows } = await owner.query('select invoice_number from mfin.ar_invoice where id = any($1::uuid[])', [created])
    const numbers = rows.map((r) => r.invoice_number)
    check(`${parallel} DISTINCT numbers`, new Set(numbers).size, parallel)
    const tail = numbers.map((n) => Number(/(\d+)\D*$/.exec(n)?.[1])).sort((a, b) => a - b)
    check('the numbers are consecutive (no gap)', tail.every((n, i) => i === 0 || n === tail[i - 1] + 1), true)
  } finally {
    await Promise.all(clients.map((c) => c.end()))
    await owner.end()
  }
  return { ok: checks.every((c) => c.ok), checks }
}
