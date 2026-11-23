-- ═══════════════════════════════════════════════════════════════════════════════
-- VERIFY 20260930234000 — MFIN import. Read-only. Expect no FAIL.
-- ═══════════════════════════════════════════════════════════════════════════════
with chk as (
  select 'I01 Import page registered and active' c,
         (select count(*) from admin.application_interface where interface_code = 'MFIN_ADM_IMPORT' and status and is_navigable
            and route = '/mfin/administration/import' and component_key = 'mfin.administration.import') = 1 ok, '' d
  union all
  select 'I02 every Chart of Accounts role grant mirrored onto Import',
         not exists (select rip.role_id, rip.privilege_id from admin.role_interface_privilege rip
                     join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ADM_COA' where rip.status
                     except
                     select rip.role_id, rip.privilege_id from admin.role_interface_privilege rip
                     join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ADM_IMPORT' where rip.status),
         (select count(*) from admin.role_interface_privilege rip join admin.application_interface ai on ai.interface_id = rip.interface_id
          where ai.interface_code = 'MFIN_ADM_IMPORT' and rip.status)::text || ' grant(s)'
  union all
  select 'I03 every Chart of Accounts user assignment mirrored onto Import',
         not exists (select ur.user_id, ur.role_id, ur.organization_id from admin.user_role ur
                     join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code = 'MFIN_ADM_COA' where ur.status
                     except
                     select ur.user_id, ur.role_id, ur.organization_id from admin.user_role ur
                     join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code = 'MFIN_ADM_IMPORT' where ur.status),
         (select count(*) from admin.user_role ur join admin.application_interface ai on ai.interface_id = ur.interface_id
          where ai.interface_code = 'MFIN_ADM_IMPORT' and ur.status)::text || ' assignment(s)'
  union all
  select 'I04 import RPC: authenticated only; helpers internal',
         has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'EXECUTE')
     and not has_function_privilege('anon', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'EXECUTE')
     and not has_function_privilege('authenticated', 'mfin.fn_mfin_import_field_spec(text)', 'EXECUTE'), ''
  union all
  select 'I05 history tables: RLS on, read-only to clients',
         (select bool_and(relrowsecurity) from pg_class where oid in ('mfin.import_job'::regclass, 'mfin.import_row'::regclass))
     and not has_table_privilege('authenticated', 'mfin.import_job', 'INSERT,UPDATE,DELETE')
     and not has_table_privilege('authenticated', 'mfin.import_row', 'INSERT,UPDATE,DELETE')
     and not has_table_privilege('anon', 'mfin.import_job', 'SELECT'), ''
  union all
  select 'I06 job counts add up',
         not exists (select 1 from mfin.import_job j where j.created_rows + j.rejected_rows + j.failed_rows <> j.total_rows
                        or j.total_rows <> (select count(*) from mfin.import_row r where r.import_job_id = j.id)),
         (select count(*) from mfin.import_job)::text || ' job(s)'
)
select c, case when ok then 'PASS' else 'FAIL' end, d from chk order by c;
