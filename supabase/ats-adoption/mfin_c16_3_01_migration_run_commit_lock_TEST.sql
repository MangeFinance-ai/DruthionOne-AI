-- C16-3 — rolled-back test: an opening write takes the migration-run lock; an ordinary write does not.
-- Run AFTER mfin_c16_3_01_migration_run_commit_lock_PROPOSED.sql, in the Supabase SQL Editor, as postgres. Everything is
-- rolled back: the last statement always raises. Read the result from the error text:
--   ERROR: C16-3 TEST PASSED (rolled back, nothing saved): ...
--   ERROR: C16-3 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C16-3 TEST FAILED: <what>
--
-- ONE session cannot show two sessions waiting for each other; that is the race script's job (BRANCH database only:
-- race/mfin_c16_race_signoff_vs_commit.sh — after C16-3 both orders must say SAFE). This TEST shows the mechanism, in
-- this session's own pg_locks, inside one transaction that is always rolled back:
--   1. copies one of the organization's invoices (or bills) as an ORDINARY document (fresh random number)
--      → accepted, and the migration-run lock of the organization is NOT held (ordinary writes do not wait);
--   2. copies it again IN IMPORT CONTEXT (as the opening importers write) → accepted, and the lock IS now held —
--      the same key fn_mfin_migration_complete / _reopen take, so a sign-off would wait for this transaction.
--   It needs a document whose book's migration is not complete (a completed book refuses step 2 by C14b-5's rule).

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c163t.target', 'ZAPPOS', true);

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c163t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_key bigint; v_kind text; v_table regclass; v_number_col text; i jsonb; v_new jsonb; v_msg text; v_state text; v_skipped text := '';
  v_held boolean;
begin
  if v_org is null then raise exception 'C16-3 TEST FAILED: c163t.target must be ZAPPOS or AMAZON.'; end if;
  if coalesce((select position('hashtextextended(''mfin.migration_run:'' || new.organization_id, 0)' in prosrc) from pg_proc
               where oid = to_regprocedure('mfin.fn_mfin_guard_migration_lock()')), 0) = 0 then
    raise exception 'C16-3 TEST FAILED: C16-3 is not applied (fn_mfin_guard_migration_lock takes no migration-run lock).';
  end if;
  v_key := hashtextextended('mfin.migration_run:' || v_org, 0);
  if exists (select 1 from pg_locks where pid = pg_backend_pid() and locktype = 'advisory' and objsubid = 1
             and classid::bigint = ((v_key >> 32) & 4294967295) and objid::bigint = (v_key & 4294967295)) then
    raise exception 'C16-3 TEST STOPPED (rolled back, nothing saved): this session already holds the migration-run lock; run the TEST in a fresh tab.';
  end if;

  foreach v_kind in array array['AR', 'AP'] loop
    v_table := case v_kind when 'AR' then 'mfin.ar_invoice'::regclass else 'mfin.ap_invoice'::regclass end;
    v_number_col := case v_kind when 'AR' then 'invoice_number' else 'internal_document_number' end;
    execute format('select to_jsonb(x) from %s x where x.organization_id = $1 and x.status = ''ACTIVE'' and not mfin.fn_mfin_migration_book_locked(x.accounting_book_id) order by x.invoice_date desc, x.id limit 1', v_table)
      into i using v_org;
    if i is null then v_skipped := v_skipped || format('%s: none outside a completed migration; ', v_kind); continue; end if;
    v_new := i - 'id' - 'posting_date' - 'posted_journal_entry_id' - 'reversal_journal_entry_id' - 'voided_at' - 'voided_by' - 'void_reason'
           || jsonb_build_object('status_code', 'DRAFT')
           || case when v_kind = 'AP' then jsonb_build_object('vendor_invoice_number', 'C16-3-TEST-V-' || upper(left(md5(random()::text || clock_timestamp()::text), 10)))
                   else '{}'::jsonb end;

    -- 1. Ordinary: no lock.
    begin
      execute format('insert into %s select * from jsonb_populate_record(null::%s, $1)', v_table, v_table)
        using v_new || jsonb_build_object('id', gen_random_uuid(), v_number_col, 'C16-3-TEST-' || upper(left(md5(random()::text || clock_timestamp()::text), 10)));
    exception when others then
      get stacked diagnostics v_msg = message_text, v_state = returned_sqlstate;
      raise exception 'C16-3 TEST STOPPED (rolled back, nothing saved): the ordinary % copy was refused by another rule: [%] %', v_kind, v_state, v_msg;
    end;
    select exists (select 1 from pg_locks where pid = pg_backend_pid() and locktype = 'advisory' and objsubid = 1
                   and classid::bigint = ((v_key >> 32) & 4294967295) and objid::bigint = (v_key & 4294967295)) into v_held;
    if v_held then raise exception 'C16-3 TEST FAILED: an ordinary % took the migration-run lock (ordinary documents must not wait for sign-off).', lower(v_kind); end if;

    -- 2. Import context (an opening item): the lock.
    perform set_config('mfin.import_context', 'on', true);
    begin
      execute format('insert into %s select * from jsonb_populate_record(null::%s, $1)', v_table, v_table)
        using v_new || jsonb_build_object('id', gen_random_uuid(), v_number_col, 'C16-3-TEST-' || upper(left(md5(random()::text || clock_timestamp()::text), 10)))
                    || case when v_kind = 'AP' then jsonb_build_object('vendor_invoice_number', 'C16-3-TEST-V-' || upper(left(md5(random()::text || clock_timestamp()::text), 10))) else '{}'::jsonb end;
    exception when others then
      get stacked diagnostics v_msg = message_text, v_state = returned_sqlstate;
      perform set_config('mfin.import_context', '', true);
      raise exception 'C16-3 TEST STOPPED (rolled back, nothing saved): the opening % copy was refused by another rule: [%] %', v_kind, v_state, v_msg;
    end;
    perform set_config('mfin.import_context', '', true);
    select exists (select 1 from pg_locks where pid = pg_backend_pid() and locktype = 'advisory' and objsubid = 1
                   and classid::bigint = ((v_key >> 32) & 4294967295) and objid::bigint = (v_key & 4294967295)) into v_held;
    if not v_held then raise exception 'C16-3 TEST FAILED: an opening % (import context) did not take the migration-run lock.', lower(v_kind); end if;

    raise exception 'C16-3 TEST PASSED (rolled back, nothing saved): org %. %: an ordinary copy of % took no lock; an opening copy (import context) took the migration-run lock (key %), the one sign-off and reopen take. %Two-session proof: the race script on a branch database.',
      v_org, v_kind, i->>v_number_col, v_key, case when v_skipped = '' then '' else 'Skipped: ' || v_skipped end;
  end loop;
  raise exception 'C16-3 TEST STOPPED (rolled back, nothing saved): nothing to exercise in org %: %', v_org, v_skipped;
end $$;

rollback;
