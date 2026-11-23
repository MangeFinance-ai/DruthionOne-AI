-- Druthion One / MFin C16-4 — the three integrity rules the repository declares and production does not have.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c16_4_01_missing_integrity_rules_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c16_4_01_missing_integrity_rules_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c16_4_01_missing_integrity_rules_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It changes no function, no row and no grant.
--
-- ============================================================================
-- THE GAP (C16_DRIFT #19, owner's schema check 2026-10-25)
-- ============================================================================
-- The repository creates these three; production has none of them (0 violating rows there today, owner-checked):
--   1. admin.role_interface_privilege UNIQUE (role_id, interface_id, privilege_id)   — 20260904120000
--   2. mfin.ar_invoice_line / ap_invoice_line UNIQUE (…_invoice_id, line_number)       — 20260914100000
--   3. mfin.account CHECK account_posting_semantics_chk                               — 20260923100000
-- Without 1, a grant can exist twice (the role screen's direct insert does not look first). Without 2, two lines of one
-- document can carry the same number, and posting (100 + line_number per journal line) would number two journal lines
-- alike. Without 3, an account can be a control account that takes manual postings, or a heading that takes them.
-- Same names and definitions as the repository files, so production then matches the repository and the test harness.
--
-- ============================================================================
-- WHAT CHANGES FOR CALLERS
-- ============================================================================
-- Nothing that works today breaks: no row violates any rule (the preflight proves it inside this transaction).
-- A write that WOULD have created a duplicate grant / line number or a contradictory account is now refused:
--   duplicate → 23505 naming the constraint or index; account → 23514 naming account_posting_semantics_chk.
-- The role screen's "add grant" (createRoleInterface, a direct insert) then shows that error instead of saving a second
-- copy. The grant-writing functions (fn_*role* of 20261007150000, the C-file grant blocks) already skip existing rows.
--
-- ============================================================================
-- LOCKING
-- ============================================================================
-- The four tables are locked SHARE ROW EXCLUSIVE before counting, so no violating row can arrive between the count and
-- the DDL. Reads continue (privilege checks read role_interface_privilege); writes to these four tables wait until this
-- transaction ends. ADD CONSTRAINT … CHECK holds ACCESS EXCLUSIVE on mfin.account while it validates (one chart's rows).
--
-- Schemas: admin, mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight: lock, drift guards, then refuse if any existing row would violate a rule.
-- ============================================================================
lock table admin.role_interface_privilege, mfin.ar_invoice_line, mfin.ap_invoice_line, mfin.account in share row exclusive mode;

do $$
declare v_rip int; v_ar int; v_ap int; v_acc int; v_cols text;
begin
  -- Drift: the columns the rules read.
  select string_agg(table_schema || '.' || table_name || '.' || column_name, ', ' order by 1) into v_cols
  from (values ('admin', 'role_interface_privilege', 'role_id'), ('admin', 'role_interface_privilege', 'interface_id'),
               ('admin', 'role_interface_privilege', 'privilege_id'), ('mfin', 'ar_invoice_line', 'ar_invoice_id'),
               ('mfin', 'ar_invoice_line', 'line_number'), ('mfin', 'ap_invoice_line', 'ap_invoice_id'), ('mfin', 'ap_invoice_line', 'line_number'),
               ('mfin', 'account', 'allow_posting'), ('mfin', 'account', 'allow_manual_posting'), ('mfin', 'account', 'control_account')) x(table_schema, table_name, column_name)
  where not exists (select 1 from information_schema.columns c
                    where c.table_schema = x.table_schema and c.table_name = x.table_name and c.column_name = x.column_name);
  if v_cols is not null then
    raise exception 'C16-4 preflight (drift): missing column(s) %. Nothing was changed.', v_cols;
  end if;

  -- Already applied (by name)?
  if exists (select 1 from pg_constraint where conname in ('role_interface_privilege_role_interface_privilege_key', 'account_posting_semantics_chk')
               and conrelid in ('admin.role_interface_privilege'::regclass, 'mfin.account'::regclass))
     or to_regclass('mfin.ar_invoice_line_number_uq') is not null or to_regclass('mfin.ap_invoice_line_number_uq') is not null then
    raise exception 'C16-4 preflight: already applied (one of the three rules exists by name). Nothing was changed.';
  end if;

  -- Drift: the same uniqueness under another name (the schema check would have shown it as a name difference).
  if exists (select 1 from pg_index i where i.indisunique and i.indpred is null and i.indexprs is null
             and ((i.indrelid = 'admin.role_interface_privilege'::regclass
                   and (select array_agg(a.attname::text order by a.attname) from pg_attribute a where a.attrelid = i.indrelid and a.attnum = any (i.indkey))
                       = array['interface_id', 'privilege_id', 'role_id'])
               or (i.indrelid = 'mfin.ar_invoice_line'::regclass
                   and (select array_agg(a.attname::text order by a.attname) from pg_attribute a where a.attrelid = i.indrelid and a.attnum = any (i.indkey))
                       = array['ar_invoice_id', 'line_number'])
               or (i.indrelid = 'mfin.ap_invoice_line'::regclass
                   and (select array_agg(a.attname::text order by a.attname) from pg_attribute a where a.attrelid = i.indrelid and a.attnum = any (i.indkey))
                       = array['ap_invoice_id', 'line_number']))) then
    raise exception 'C16-4 preflight (drift): one of these uniques already exists under another name — re-run the schema check. Nothing was changed.';
  end if;

  -- Rows that would violate a rule (expect 0 each; VERIFY query 2 lists them).
  select count(*) into v_rip from (select 1 from admin.role_interface_privilege
    where role_id is not null and interface_id is not null and privilege_id is not null
    group by role_id, interface_id, privilege_id having count(*) > 1) d;
  select count(*) into v_ar from (select 1 from mfin.ar_invoice_line where line_number is not null
    group by ar_invoice_id, line_number having count(*) > 1) d;
  select count(*) into v_ap from (select 1 from mfin.ap_invoice_line where line_number is not null
    group by ap_invoice_id, line_number having count(*) > 1) d;
  select count(*) into v_acc from mfin.account
  where ((allow_posting or not allow_manual_posting) and (not control_account or allow_posting)
         and (not control_account or not allow_manual_posting)) is false;
  if v_rip + v_ar + v_ap + v_acc > 0 then
    raise exception 'C16-4 preflight: existing rows would violate the new rules — duplicate grants: % group(s); duplicate AR line numbers: %; duplicate AP line numbers: %; accounts with contradictory posting flags: %. Run VERIFY query 2, fix those rows, then apply again. Nothing was changed.',
      v_rip, v_ar, v_ap, v_acc using errcode = '23514';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The three rules (names and definitions exactly as the repository's migrations).
-- ============================================================================
alter table admin.role_interface_privilege
  add constraint role_interface_privilege_role_interface_privilege_key unique (role_id, interface_id, privilege_id);

create unique index ar_invoice_line_number_uq on mfin.ar_invoice_line (ar_invoice_id, line_number);
create unique index ap_invoice_line_number_uq on mfin.ap_invoice_line (ap_invoice_id, line_number);

alter table mfin.account add constraint account_posting_semantics_chk check (
  (allow_posting or not allow_manual_posting)
  and (not control_account or allow_posting)
  and (not control_account or not allow_manual_posting)
);

-- ============================================================================
-- PART 3 — Postcheck.
-- ============================================================================
do $$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'admin.role_interface_privilege'::regclass
                 and conname = 'role_interface_privilege_role_interface_privilege_key' and contype = 'u') then
    raise exception 'C16-4 postcheck: the grant unique is missing.';
  end if;
  if (select count(*) from pg_index where indisunique and indexrelid in (to_regclass('mfin.ar_invoice_line_number_uq'), to_regclass('mfin.ap_invoice_line_number_uq'))) <> 2 then
    raise exception 'C16-4 postcheck: the two line-number uniques are missing.';
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'mfin.account'::regclass and conname = 'account_posting_semantics_chk'
                 and contype = 'c' and convalidated) then
    raise exception 'C16-4 postcheck: account_posting_semantics_chk is missing or not validated.';
  end if;
  raise notice 'C16-4 applied: grant unique, AR/AP line-number uniques, account posting-semantics check. No row changed.';
end $$;

notify pgrst, 'reload schema';

commit;
