-- Read-only verify for mfin_c13_01_reports_PROPOSED.sql. Selects only; safe before or after applying.

-- 1. The report functions: the existing one and C13's two.
select p.oid::regprocedure as signature, p.prosecdef, p.provolatile, p.proconfig,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and p.proname in ('fn_mfin_run_report', 'fn_mfin_bank_recon_report', 'fn_mfin_report_export')
order by 1;

-- 2. Who can EXPORT each report in orgs 180 and 221: export needs a role ASSIGNED on the report's
--    interface whose grant there includes DOWNLOAD (FULL_ACCESS never does). One row per user/report.
select ai.interface_code, ur.organization_id, ur.auth_user_id,
       string_agg(distinct r.role_code::text, ',') as roles_on_interface,
       bool_or(p.privilege_code::text = 'READ' or p.privilege_code::text = 'FULL_ACCESS') as can_read,
       bool_or(p.privilege_code::text = 'DOWNLOAD') as can_export
from admin.user_role ur
join admin.role r on r.role_id = ur.role_id
join admin.application_interface ai on ai.interface_id = ur.interface_id
left join admin.role_interface_privilege rip on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id and rip.status and rip.effect = 'ALLOW'
left join admin.privilege p on p.privilege_id = rip.privilege_id
where ai.interface_code in ('MFIN_RPT_TB', 'MFIN_RPT_BS', 'MFIN_RPT_IS', 'MFIN_RPT_AR', 'MFIN_RPT_AP', 'MFIN_RPT_MARGIN', 'MFIN_ACC_BANK_RECON')
  and ur.organization_id in (180, 221) and ur.status
group by 1, 2, 3 order by 1, 2, 3;

-- 3. Exports so far (audit trail).
select organization_id, actor, occurred_at, detail ->> 'reportKey' as report_key, (detail ->> 'rowCount')::int as row_count
from mfin.audit_event where event_type = 'REPORT_EXPORTED' order by occurred_at desc limit 50;
