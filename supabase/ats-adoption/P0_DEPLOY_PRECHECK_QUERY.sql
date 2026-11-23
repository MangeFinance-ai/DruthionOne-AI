-- P0 deployment pre-check — READ-ONLY. Run this once before starting
-- docs/mfin-playbook/reports/MFIN_P0_deployment_runbook_2026-10-30.md's three steps, and again
-- after each one. It writes nothing and calls nothing that writes.
--
-- One row per step, in deployment order:
--   1  mfin_p12_collections_posted_and_unapplied_PROPOSED.sql
--   2  mfin_006_01_collections_expenses_book_scope_PROPOSED.sql   (must follow step 1)
--   3  mfin_p06g2_01_recon_history_PROPOSED.sql                   (independent of 1 and 2)
--
-- `ok = true` means "this step's expected PRE-apply state is exactly what this file was
-- written against — safe to run now." Once a step is applied, re-running this query turns
-- that step's `ok` to `false` (its objects have moved to the step's AFTER state, or now
-- exist when the pre-check expects them not to) — the same query that says "safe to start"
-- also says "already done, do not run this again."
--
-- Every md5 pin below is copied from the PROPOSED files' own preflights (see the runbook);
-- none is recomputed here, so this file can never silently drift from what will actually be
-- checked when each PROPOSED file runs its own preflight.

with s1 as (
  -- Step 1 — P12. Needs: both collections functions at their pre-P12 body (either line
  -- ending), and the columns P12's own preflight checks.
  select
    (
      (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_list_collections(jsonb)'))
        in ('bfff20b198908754baaeb8e44dc9ea73', 'b20e69c0a5a44c9199fbc09ff2d05313')
      and
      (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_collections_summary(jsonb)'))
        in ('ca935fd37776d34cf203bed0041e723b', '608c97a1ce7585a2e973df3ea01bfc7c')
      and not exists (
        select 1 from (values
          ('ar_invoice', 'status_code'), ('receipt', 'transaction_amount'), ('receipt', 'receipt_date'),
          ('receipt', 'status'), ('receipt', 'status_code'), ('receipt', 'organization_id'),
          ('receipt_allocation', 'receipt_id'), ('receipt_allocation', 'allocated_txn_amount'),
          ('receipt_allocation', 'status')) x(t, c)
        where not exists (select 1 from information_schema.columns ic
          where ic.table_schema = 'mfin' and ic.table_name = x.t and ic.column_name = x.c)
      )
    ) as ok
),
s2 as (
  -- Step 2 — mfin_006_01. Needs: both collections functions at P12's AFTER body (either
  -- line ending — i.e. step 1 already ran), fn_mfin_list_expenses at its own pre-fix body
  -- (either line ending, independent of P12), and the accounting_book_id columns it filters on.
  select
    (
      (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_list_collections(jsonb)'))
        in ('6a5b6fb6ac692e604082e839f0279a48', '7f47244e92224c95083aae42e36a54ed')
      and
      (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_collections_summary(jsonb)'))
        in ('cc5c198e4dcf2b18a2e1ffa59512a567', '88c93f6d333befbf9b4c80869dc91fa6')
      and
      (select md5(prosrc) from pg_proc where oid = to_regprocedure('mfin.fn_mfin_list_expenses(jsonb)'))
        in ('4a9faf767b70d01649f31b802f27db8c', 'ed8e2f0c6df97fc4d4fae842d0af49fe')
      and not exists (
        select 1 from (values ('ar_invoice', 'accounting_book_id'), ('ap_invoice', 'accounting_book_id'),
          ('receipt', 'accounting_book_id')) x(t, c)
        where not exists (select 1 from information_schema.columns ic
          where ic.table_schema = 'mfin' and ic.table_name = x.t and ic.column_name = x.c)
      )
    ) as ok
),
s3 as (
  -- Step 3 — P06G2. Needs: bank_reconciliation(_event) present with the expected shape, RLS
  -- enabled on the event table, the two helper functions it calls, and its OWN function not
  -- already created (this step is pure CREATE, not an in-place rewrite, so "already exists"
  -- is itself the "already applied" signal, not a different body).
  select
    (
      to_regclass('mfin.bank_reconciliation_event') is not null
      and to_regclass('mfin.bank_reconciliation') is not null
      and exists (select 1 from information_schema.columns
            where table_schema = 'mfin' and table_name = 'bank_reconciliation' and column_name = 'organization_id')
      and not exists (
        select 1 from (values
          ('id', 'uuid'), ('organization_id', 'bigint'), ('reconciliation_id', 'uuid'), ('action', 'text'),
          ('actor', 'uuid'), ('at', 'timestamp with time zone'), ('payload', 'jsonb')) w(col, want)
        left join information_schema.columns c
          on c.table_schema = 'mfin' and c.table_name = 'bank_reconciliation_event' and c.column_name = w.col
        where c.data_type is distinct from w.want
      )
      and coalesce((select relrowsecurity from pg_class where oid = 'mfin.bank_reconciliation_event'::regclass), false)
      and to_regprocedure('mfin.fn_mfin_read_org(text)') is not null
      and to_regprocedure('admin.fn_session_must_change_password()') is not null
      and to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)') is null
    ) as ok
)
select 1 as step, 'mfin_p12_collections_posted_and_unapplied_PROPOSED.sql' as file, ok,
  case when ok then 'safe to apply now'
       else 'either already applied, or a function/column it needs is not in the expected pre-apply state — do not apply; re-read the file''s own preflight error first'
  end as detail
from s1
union all
select 2, 'mfin_006_01_collections_expenses_book_scope_PROPOSED.sql', ok,
  case when ok then 'safe to apply now (P12 confirmed already applied)'
       else 'either P12 has not been applied yet, this step is already applied, or a column it needs is missing — do not apply'
  end as detail
from s2
union all
select 3, 'mfin_p06g2_01_recon_history_PROPOSED.sql', ok,
  case when ok then 'safe to apply now'
       else 'either already applied (the function already exists), or a table/column/helper it needs is missing — do not apply'
  end as detail
from s3
order by step;
