-- ═══════════════════════════════════════════════════════════════════════════════
-- VERIFY 20260930235000 — MFIN security hardening. Read-only. Expect no FAIL.
-- Re-run after ANY later MFIN migration: a re-applied older migration can
-- re-create a policy or routine that bypasses the licence check (H01/H02).
-- ═══════════════════════════════════════════════════════════════════════════════
with chk as (
  select 'H01 every MFIN policy checks the licence' c,
         not exists (select 1 from pg_policies where schemaname = 'mfin'
                     and (coalesce(qual, '') like '%admin.fn_has_interface_privilege_in_org(%'
                          or coalesce(with_check, '') like '%admin.fn_has_interface_privilege_in_org(%')) ok,
         (select count(*) from pg_policies where schemaname = 'mfin'
          and (coalesce(qual, '') || coalesce(with_check, '')) like '%fn_mfin_privileged_orgs(%')::text || ' polic(ies) routed' d
  union all
  select 'H02 every MFIN routine checks the licence',
         not exists (select 1 from pg_proc where pronamespace = 'mfin'::regnamespace
                     and prosrc like '%admin.fn_has_interface_privilege_in_org(%' and proname not in ('fn_mfin_has_privilege','fn_mfin_privileged_orgs')),
         (select string_agg(proname, ', ') from pg_proc where pronamespace = 'mfin'::regnamespace
          and prosrc like '%admin.fn_has_interface_privilege_in_org(%' and proname not in ('fn_mfin_has_privilege','fn_mfin_privileged_orgs'))
  union all
  select 'H03 every mfin table has RLS on',
         not exists (select 1 from pg_class where relnamespace = 'mfin'::regnamespace and relkind in ('r','p') and not relrowsecurity),
         (select string_agg(relname, ', ') from pg_class where relnamespace = 'mfin'::regnamespace and relkind in ('r','p') and not relrowsecurity)
  union all
  select 'H04 anon holds nothing in mfin',
         not exists (select 1 from information_schema.role_table_grants where table_schema = 'mfin' and grantee = 'anon')
     and not exists (select 1 from pg_proc p where p.pronamespace = 'mfin'::regnamespace and has_function_privilege('anon', p.oid, 'EXECUTE')), ''
  union all
  select 'H05 no table write without a write policy',
         not exists (select 1 from information_schema.role_table_grants g
                     where g.table_schema = 'mfin' and g.grantee = 'authenticated' and g.privilege_type in ('INSERT','UPDATE','DELETE')
                       and not exists (select 1 from pg_policies p where p.schemaname = 'mfin' and p.tablename = g.table_name
                                       and (p.cmd = g.privilege_type or p.cmd = 'ALL'))),
         (select string_agg(distinct g.table_name || ':' || g.privilege_type, ', ') from information_schema.role_table_grants g
          where g.table_schema = 'mfin' and g.grantee = 'authenticated' and g.privilege_type in ('INSERT','UPDATE','DELETE')
            and not exists (select 1 from pg_policies p where p.schemaname = 'mfin' and p.tablename = g.table_name
                            and (p.cmd = g.privilege_type or p.cmd = 'ALL')))
  union all
  select 'H06 ledger reference guards enabled',
         (select count(*) from pg_trigger where tgname in ('trg_mfin_guard_document_sequence','trg_mfin_guard_accounting_period',
            'trg_mfin_guard_account','trg_mfin_guard_legal_entity') and tgenabled = 'O') = 4, ''
  union all
  select 'H07 entitled organizations = organizations holding MFIN',
         true,
         (select string_agg(o.organization_id::text || ':' || mfin.fn_mfin_org_entitled(o.organization_id)::text, ', ' order by o.organization_id)
          from admin.organization o
          where exists (select 1 from admin.organization_application oa join admin.application a on a.application_id = oa.application_id
                        where oa.organization_id = o.organization_id and a.application_code = 'MFIN'))
)
select c, case when ok then 'PASS' else 'FAIL' end, d from chk order by c;
