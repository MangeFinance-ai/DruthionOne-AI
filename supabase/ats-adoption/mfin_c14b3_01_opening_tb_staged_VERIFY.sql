-- Read-only verify for mfin_c14b3_01_opening_tb_staged_PROPOSED.sql. Selects only.
-- Query 0 runs before or after applying; 1-5 read what C14b-3 creates, so they only work afterwards.

-- 0. Readiness: the bodies C14b-3 replaces (expect the md5s its preflight pins before applying) and the live posting
--    function (expect bb015ca7…, not client-executable: C14b-0).
select p.oid::regprocedure as signature, md5(p.prosrc) as body_md5, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute
from pg_proc p
where p.oid in (to_regprocedure('mfin.fn_mfin_import_stage(jsonb)'), to_regprocedure('mfin.fn_mfin_import_commit(jsonb)'),
                to_regprocedure('mfin.fn_mfin_import_center_screen(text)'), to_regprocedure('mfin.fn_mfin_import_center_job_json(uuid)'),
                to_regprocedure('mfin.fn_mfin_import_mapping_problems(text,jsonb,jsonb)'), to_regprocedure('mfin.fn_mfin_import_template(jsonb)'),
                to_regprocedure('mfin.fn_mfin_post_opening_balances(jsonb)'))
order by 1;

-- ── After applying ─────────────────────────────────────────────────────────

-- 1. The private posting copy is still the live function with only its privilege line changed (expect true).
select (select replace(prosrc, 'v_org := mfin.fn_mfin_write_org(''MFIN_ADM_IMPORT'', ''IMPORT'');', 'v_org := mfin.fn_mfin_write_org(''MFIN_ADM_PERIOD'', ''CREATE'');')
        from pg_proc where oid = 'mfin.fn_mfin_post_opening_balances_staged(jsonb)'::regprocedure)
       = (select prosrc from pg_proc where oid = 'mfin.fn_mfin_post_opening_balances(jsonb)'::regprocedure) as posting_copy_in_sync,
       has_function_privilege('authenticated', 'mfin.fn_mfin_post_opening_balances_staged(jsonb)', 'execute') as copy_client_executable;

-- 2. Who can stage an opening trial balance, per organization: IMPORT on MFIN_ADM_IMPORT and IMPORT on MFIN_ACC_JOURNAL
--    (roles assigned on each interface). The session must also be an active app user with the organization active.
with priv as (
  select ur.organization_id as org, ur.auth_user_id as uid, ai.interface_code as code, r.role_code::text as role, p.privilege_code::text as privilege
  from admin.user_role ur join admin.role r on r.role_id = ur.role_id join admin.application_interface ai on ai.interface_id = ur.interface_id
  join admin.role_interface_privilege rip on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id and rip.status and rip.effect = 'ALLOW'
  join admin.privilege p on p.privilege_id = rip.privilege_id
  where ur.status and ur.organization_id in (180, 221) and ai.interface_code in ('MFIN_ADM_IMPORT', 'MFIN_ACC_JOURNAL'))
select org as organization_id, uid as auth_user_id, string_agg(distinct role, ',') as roles,
       bool_or(code = 'MFIN_ADM_IMPORT' and privilege = 'IMPORT') as import_on_import,
       bool_or(code = 'MFIN_ACC_JOURNAL' and privilege = 'IMPORT') as import_on_journal,
       bool_or(code = 'MFIN_ADM_IMPORT' and privilege = 'IMPORT') and bool_or(code = 'MFIN_ACC_JOURNAL' and privilege = 'IMPORT') as can_stage_opening_tb
from priv group by 1, 2 order by 1, 6 desc, 3;

-- 3. Live opening balances per book (a posted OPENING_BALANCE journal not reversed): staging an opening-tb for that
--    book is refused until it is reversed.
select ab.organization_id, to_jsonb(ab) ->> 'book_code' as book_code, je.journal_number, je.journal_date, je.created_by
from mfin.journal_entry je join mfin.accounting_book ab on ab.id = je.accounting_book_id
where je.source_document_type = 'OPENING_BALANCE' and je.reversal_journal_entry_id is null and je.journal_number not like '%-REV'
order by 1, 2;

-- 4. opening-tb staged jobs per organization, origin and status, with their journals.
select organization_id, origin, status, count(*) as jobs, string_agg(journal_entry_id::text, ', ') as journals
from mfin.import_stage_job where import_type = 'opening-tb' group by 1, 2, 3 order by 1, 2, 3;

-- 5. The IMPORT grants this file added, and the opening-tb audit trail.
select r.role_code::text as role_code, ai.interface_code, p.privilege_code::text as privilege_code
from mfin.migration_grant_ledger g join admin.role r on r.role_id = g.role_id join admin.privilege p on p.privilege_id = g.privilege_id
join admin.application_interface ai on ai.interface_id = g.interface_id where g.migration_code = 'C14b3' order by 1;
select organization_id, occurred_at, event_type, entity_id, actor, detail ->> 'refusal' as refusal, detail
from mfin.audit_event where event_type like 'IMPORT_%' and detail ->> 'importType' = 'opening-tb' order by occurred_at desc limit 50;
