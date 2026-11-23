-- Read-only verify for mfin_c12_01_recon_workflow_PROPOSED.sql. Selects only; safe before or after
-- applying (query 4 lists nothing before). The workflow needs signed-in users: see
-- mfin_c11_01_matching_engine_TEST.sql for a rolled-back end-to-end run.

-- 1. Which version each changed function body is.
select p.proname, md5(p.prosrc) as body_md5,
       case md5(p.prosrc)
         when '69800c04cd8587605c895f6c3eed8bba' then 'C7'  when '1d0b609d96e8fb771c2dcf8f3f4d862e' then 'C12'
         when '25a939b0d98191a586dfe4f2eb9558b6' then 'C11' when '8f30014268e3d5a6b058e7ff47b9880c' then 'C12'
         when '2e44b33427502d7fee2612b50255fdca' then 'C11b' when 'c611c0f1a76e1cad0d8791826a75521e' then 'C12'
         when '3065ef2602cf7472efcad80ff3bc66dc' then 'C11b' when 'f4ef478c9d98bc2a500554bb97e0f05b' then 'C12'
         else 'UNKNOWN - drifted' end as version
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and p.proname in ('fn_mfin_guard_recon_match_immutable', 'fn_mfin_guard_recon_match_alignment',
                                           'fn_mfin_bank_recon_auto_match', 'fn_mfin_bank_recon_summary')
order by 1;

-- 2. The two match-table constraints and the pre-start unique index.
select c.conname, pg_get_constraintdef(c.oid) from pg_constraint c
where c.conrelid = 'mfin.bank_reconciliation_match'::regclass
  and c.conname in ('chk_mfin_recon_match_confirmed_requires_gl', 'bank_reconciliation_match_disposition_check');
select indexname, indexdef from pg_indexes where schemaname = 'mfin' and indexname like 'uq_mfin_recon_match_%_confirmed' order by 1;

-- 3. C12's functions: definer, search_path, execute (the four helpers and the trigger function: nobody).
select p.oid::regprocedure as signature, p.prosecdef, p.proconfig,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and (p.proname like 'fn_mfin_bank_recon_%' or p.proname in ('fn_mfin_recon_snapshot_hash', 'fn_mfin_guard_recon_prestart_item'))
order by 1;

-- 4. Reconciliations by status, with their certificate hash and whether it still verifies.
select r.id, r.organization_id, r.statement_id, r.period_end, r.status, r.version, r.prepared_by, r.submitted_by, r.approved_by,
       r.snapshot_sha256,
       case when r.status = 'APPROVED' then encode(sha256(convert_to(r.snapshot::text, 'UTF8')), 'hex') = r.snapshot_sha256 end as snapshot_verifies,
       (select count(*) from mfin.bank_reconciliation_match m where m.reconciliation_id = r.id and m.status = 'CONFIRMED') as confirmed,
       (select count(*) from mfin.bank_reconciliation_match m where m.reconciliation_id = r.id and m.status = 'EXCEPTION') as exceptions
from mfin.bank_reconciliation r order by r.created_at desc;

-- 5. Who in each test organization can approve (an approver needs a role ASSIGNED on
--    MFIN_ACC_BANK_RECON whose grant there includes APPROVE; FULL_ACCESS never does).
select ur.organization_id, ur.auth_user_id, r.role_code::text as role_code,
       bool_or(p.privilege_code::text = 'APPROVE') as role_grants_approve_on_screen
from admin.user_role ur
join admin.role r on r.role_id = ur.role_id
join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code = 'MFIN_ACC_BANK_RECON'
left join admin.role_interface_privilege rip on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id and rip.status and rip.effect = 'ALLOW'
left join admin.privilege p on p.privilege_id = rip.privilege_id
where ur.organization_id in (180, 221) and ur.status
group by 1, 2, 3 order by 1, 2;
