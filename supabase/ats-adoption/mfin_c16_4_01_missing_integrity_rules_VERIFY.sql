-- Read-only verify for mfin_c16_4_01_missing_integrity_rules_PROPOSED.sql. Selects only.
-- Query 2 is useful BEFORE applying too: it lists every row the preflight would refuse on (expect none).

-- 1. The three rules (expect 4 rows after applying: the grant unique, two line-number uniques, the account check).
select conrelid::regclass as on_table, conname as name, 'CONSTRAINT' as kind, pg_get_constraintdef(oid) as definition, convalidated as validated
from pg_constraint
where (conrelid = 'admin.role_interface_privilege'::regclass and conname = 'role_interface_privilege_role_interface_privilege_key')
   or (conrelid = 'mfin.account'::regclass and conname = 'account_posting_semantics_chk')
union all
select indrelid::regclass, indexrelid::regclass::text, 'UNIQUE INDEX', pg_get_indexdef(indexrelid), indisvalid
from pg_index where indexrelid in (to_regclass('mfin.ar_invoice_line_number_uq'), to_regclass('mfin.ap_invoice_line_number_uq'))
order by 1, 2;

-- 2. Rows that violate (or would violate) a rule (expect none).
select 'duplicate grant' as problem, rip.role_id::text as k1, rip.interface_id::text as k2, rip.privilege_id::text as k3,
       count(*) as copies, string_agg(rip.role_interface_privilege_id::text, ', ' order by rip.role_interface_privilege_id) as ids
from admin.role_interface_privilege rip
where rip.role_id is not null and rip.interface_id is not null and rip.privilege_id is not null
group by rip.role_id, rip.interface_id, rip.privilege_id having count(*) > 1
union all
select 'duplicate AR line number', l.ar_invoice_id::text, l.line_number::text, null, count(*), string_agg(l.id::text, ', ' order by l.id::text)
from mfin.ar_invoice_line l where l.line_number is not null group by l.ar_invoice_id, l.line_number having count(*) > 1
union all
select 'duplicate AP line number', l.ap_invoice_id::text, l.line_number::text, null, count(*), string_agg(l.id::text, ', ' order by l.id::text)
from mfin.ap_invoice_line l where l.line_number is not null group by l.ap_invoice_id, l.line_number having count(*) > 1
union all
select 'account posting flags', a.account_code, format('posting=%s manual=%s control=%s', a.allow_posting, a.allow_manual_posting, a.control_account),
       a.chart_of_accounts_id::text, 1, a.id::text
from mfin.account a
where ((a.allow_posting or not a.allow_manual_posting) and (not a.control_account or a.allow_posting)
       and (not a.control_account or not a.allow_manual_posting)) is false
order by 1, 2, 3;
