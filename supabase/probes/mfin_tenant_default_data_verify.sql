-- ═══════════════════════════════════════════════════════════════════════════════
-- VERIFY 20260930230500 — MFIN tenant default data. Read-only. Expect no FAIL.
-- ═══════════════════════════════════════════════════════════════════════════════
with app as (select application_id from admin.application where application_code = 'MFIN' and status),
ent as (
  select o.organization_id from admin.organization o, app
  where o.status and o.organization_id is distinct from admin.fn_provider_organization_id()
    and exists (select 1 from admin.organization_application oa
                where oa.organization_id = o.organization_id and oa.application_id = app.application_id and oa.status)
    and admin.fn_effective_organization_application(o.organization_id, app.application_id)),
chk as (
  select 'V01 routines present' c,
         (select count(*) from (values ('mfin.fn_mfin_provision_organization_defaults(bigint,uuid)'),('mfin.fn_mfin_setup_organization()'),
            ('mfin.fn_mfin_setup_status()'),('mfin.fn_mfin_on_organization_application_grant()'),('mfin.fn_mfin_ensure_fiscal_years(uuid,date,uuid)'),
            ('mfin.fn_mfin_ensure_currency(text,uuid)'),('mfin.fn_mfin_system_actor(bigint)'),('mfin.fn_mfin_oob_account_spec()'),
            ('mfin.fn_mfin_oob_currency_spec()'),('mfin.fn_mfin_oob_country_currency_spec()')) v(s) where to_regprocedure(v.s) is null) = 0 ok,
         'all 10 routines resolve' d
  union all
  select 'V02 grant trigger enabled',
         exists (select 1 from pg_trigger where tgrelid = 'admin.organization_application'::regclass
                 and tgname = 'trg_mfin_provision_on_grant' and tgenabled = 'O'), 'AFTER INSERT/UPDATE on admin.organization_application'
  union all
  select 'V03 internal provisioner not client-callable',
         not has_function_privilege('authenticated', 'mfin.fn_mfin_provision_organization_defaults(bigint,uuid)', 'EXECUTE')
         and not has_function_privilege('anon', 'mfin.fn_mfin_provision_organization_defaults(bigint,uuid)', 'EXECUTE'),
         'authenticated/anon cannot execute'
  union all
  select 'V04 setup RPCs callable by authenticated only',
         has_function_privilege('authenticated', 'mfin.fn_mfin_setup_organization()', 'EXECUTE')
         and has_function_privilege('authenticated', 'mfin.fn_mfin_setup_status()', 'EXECUTE')
         and not has_function_privilege('anon', 'mfin.fn_mfin_setup_organization()', 'EXECUTE'), 'grants'
  union all
  select 'V05 definer posture',
         not exists (select 1 from pg_proc p where p.pronamespace = 'mfin'::regnamespace
           and p.proname in ('fn_mfin_provision_organization_defaults','fn_mfin_setup_organization','fn_mfin_setup_status',
                             'fn_mfin_on_organization_application_grant','fn_mfin_ensure_fiscal_years','fn_mfin_ensure_currency','fn_mfin_system_actor')
           and (not p.prosecdef or pg_get_userbyid(p.proowner) <> 'postgres' or p.proconfig is null)), 'SECURITY DEFINER, owner postgres, pinned search_path'
  union all
  select 'V06 project.customer_id nullable',
         exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'project'
                 and column_name = 'customer_id' and is_nullable = 'YES'), 'General project needs no customer'
  union all
  select 'V07 USD and INR exist', (select count(*) from mfin.currency where currency_code in ('USD','INR')) = 2, 'global currencies'
  union all
  select 'V08 every entitled org has a legal entity',
         not exists (select 1 from ent where not exists (select 1 from mfin.legal_entity le where le.organization_id = ent.organization_id)),
         coalesce((select string_agg(organization_id::text, ',') from ent), '(no entitled orgs)')
  union all
  select 'V09 every entitled org has book + postable accounts + terms',
         not exists (select 1 from ent where not exists (select 1 from mfin.accounting_book x where x.organization_id = ent.organization_id)
                        or not exists (select 1 from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
                                       where c.organization_id = ent.organization_id and a.allow_posting)
                        or not exists (select 1 from mfin.payment_term x where x.organization_id = ent.organization_id)), ''
  union all
  select 'V10 every entitled org has an open period and 4 sequences for today',
         not exists (select 1 from ent where
           (select count(*) from mfin.accounting_period ap join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
              join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
             where fc.organization_id = ent.organization_id and current_date between ap.start_date and ap.end_date) = 0
           or (select count(distinct ds.document_type_code) from mfin.document_sequence ds join mfin.fiscal_year fy on fy.id = ds.fiscal_year_id
             where ds.organization_id = ent.organization_id and ds.status = 'ACTIVE' and current_date between fy.start_date and fy.end_date) < 4), ''
  union all
  select 'V11 every entitled org has the General project',
         not exists (select 1 from ent where not exists (select 1 from mfin.project p where p.organization_id = ent.organization_id
                                                           and upper(p.project_code) = 'GENERAL')), ''
  union all
  select 'V12 provider org has no MFIN books',
         not exists (select 1 from mfin.legal_entity le where le.organization_id = admin.fn_provider_organization_id()), ''
  union all
  select 'V13 standard charts complete (62 accounts, parents wired)',
         not exists (select 1 from mfin.chart_of_accounts c where c.coa_code = 'SIMPLE-IT-CONSULTING'
           and ((select count(*) from mfin.account a where a.chart_of_accounts_id = c.id) < 62
             or exists (select 1 from mfin.account a join mfin.fn_mfin_oob_account_spec() s on s.account_code = a.account_code
                        where a.chart_of_accounts_id = c.id and s.parent_code is not null and a.parent_account_id is null))), ''
  union all
  select 'V14 no duplicate defaults (terms / sequences / General)',
         not exists (select 1 from mfin.payment_term group by organization_id, upper(term_code) having count(*) > 1)
         and not exists (select 1 from mfin.document_sequence group by organization_id, legal_entity_id, document_type_code, fiscal_year_id having count(*) > 1)
         and not exists (select 1 from mfin.project where upper(project_code) = 'GENERAL' group by organization_id, legal_entity_id having count(*) > 1), '')
select c as check_name, case when ok then 'PASS' else 'FAIL' end as result, d as detail from chk order by c;
