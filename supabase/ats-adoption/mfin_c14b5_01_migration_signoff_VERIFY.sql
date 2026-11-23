-- Read-only verify for mfin_c14b5_01_migration_signoff_PROPOSED.sql. Selects only; run after applying.

-- 1. Who may complete and reopen, per organization: IMPORT (zero-difference completion) and APPROVE (completion with
--    differences, reopening) on MFIN_ADM_IMPORT, from role assignments. The session must also be usable.
select ur.organization_id, ur.auth_user_id, string_agg(distinct r.role_code::text, ',') as roles,
       bool_or(p.privilege_code::text = 'IMPORT') as can_complete_zero_difference,
       bool_or(p.privilege_code::text = 'APPROVE') as can_sign_off_differences_and_reopen
from admin.user_role ur join admin.role r on r.role_id = ur.role_id
join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code = 'MFIN_ADM_IMPORT'
join admin.role_interface_privilege rip on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id and rip.status and rip.effect = 'ALLOW'
join admin.privilege p on p.privilege_id = rip.privilege_id
where ur.status and ur.organization_id in (180, 221)
group by 1, 2 order by 1, 5 desc, 4 desc;

-- 2. Runs: status, who completed, with differences or not, reopen history; and which books are locked.
select r.organization_id, to_jsonb(ab) ->> 'book_code' as book_code, r.id as run_id, r.status, r.cutover_date, r.completed_at, r.completed_by,
       r.signed_off_with_differences, r.completion_note, r.reopen_count, r.reopened_at, r.reopen_reason,
       mfin.fn_mfin_migration_book_locked(r.accounting_book_id) as book_locked
from mfin.migration_run r join mfin.accounting_book ab on ab.id = r.accounting_book_id order by 1, 2;

-- 3. The lock triggers (expect three, enabled) and the APPROVE grants this file added.
select tgrelid::regclass as on_table, tgname, tgenabled from pg_trigger where not tgisinternal and tgname like 'trg_mfin_0_migration_lock%' order by 1;
select r.role_code::text as role_code, ai.interface_code, p.privilege_code::text as privilege_code
from mfin.migration_grant_ledger g join admin.role r on r.role_id = g.role_id join admin.privilege p on p.privilege_id = g.privilege_id
join admin.application_interface ai on ai.interface_id = g.interface_id where g.migration_code = 'C14b5' order by 1;

-- 4. Completions and reopenings.
select organization_id, occurred_at, event_type, entity_id as run_id, actor, detail - 'compare' as detail
from mfin.audit_event where event_type in ('MIGRATION_COMPLETED', 'MIGRATION_REOPENED') order by occurred_at desc limit 50;
