-- WFO-012 read-only verification. Safe to run any time; every statement is a SELECT.

-- 1. Which WFO-012 objects exist?
select t.name, to_regclass('wfo.' || t.name) is not null as installed
from unnest(array['wfo_document_type','wfo_process_template','wfo_process_template_task','wfo_process_template_task_dependency',
  'wfo_process_template_requirement','wfo_process_template_requirement_type','wfo_employee_process','wfo_lifecycle_task',
  'wfo_lifecycle_task_dependency','wfo_lifecycle_requirement','wfo_lifecycle_task_evidence','wfo_lifecycle_task_approval',
  'wfo_integration_event']) as t(name);

-- 2. Functions.
select p.proname, pg_get_function_identity_arguments(p.oid), p.prosecdef as security_definer
from pg_proc p where p.pronamespace = 'wfo'::regnamespace
  and p.proname in ('fn_publish_process_template','fn_start_employee_journey','fn_review_employee_document',
                    'fn_lifecycle_requirement_satisfied','fn_complete_lifecycle_task');

-- 3. RLS on and both restrictive guards present on every new table.
select c.relname, c.relrowsecurity,
  bool_or(p.polname = 'active_organization_only' and not p.polpermissive) as org_guard,
  bool_or(p.polname = 'must_change_password_guard' and not p.polpermissive) as pwd_guard
from pg_class c left join pg_policy p on p.polrelid = c.oid
where c.relnamespace = 'wfo'::regnamespace and c.relname like any(array['wfo_document_type','wfo_process_template%','wfo_employee_process','wfo_lifecycle%','wfo_integration_event'])
  and c.relkind = 'r'
group by c.relname, c.relrowsecurity order by 1;

-- 4. wfo_employee_document evolution (02).
select column_name, data_type from information_schema.columns
where table_schema = 'wfo' and table_name = 'wfo_employee_document'
  and column_name in ('document_type_id','version_number','review_status','issuing_country_code','expires_on','reviewed_by');
select conname from pg_constraint where conrelid = 'wfo.wfo_employee_document'::regclass
  and conname = 'wfo_employee_document_employee_type_key';   -- expect 1 row before AND after 02 (resume upsert target)
select policyname, cmd, permissive from pg_policies
where (schemaname = 'wfo' and tablename = 'wfo_employee_document') or (schemaname = 'storage' and policyname like any(array['wfo_%','employee manages own documents']))
order by 1;   -- after 02: + evidence_scope (RESTRICTIVE), task_insert, evidence_self_select, compliance_select, reviewer_read, wfo_evidence_object_no_update/no_delete (RESTRICTIVE)
select count(*) filter (where document_type_id is null) as resume_rows, count(*) filter (where document_type_id is not null) as evidence_rows
from wfo.wfo_employee_document;   -- errors before 02 (column absent): expected

-- 5. Grants: clients must not write runtime tables directly.
select table_name, privilege_type from information_schema.role_table_grants
where grantee = 'authenticated' and table_schema = 'wfo'
  and table_name in ('wfo_employee_process','wfo_lifecycle_task','wfo_lifecycle_requirement','wfo_integration_event')
order by 1, 2;   -- expect SELECT only, and nothing for wfo_integration_event

-- 6. Interfaces the screens depend on (registration is Phase 5).
select interface_code, module_id, interface_type, route, component_key, is_navigable, status from admin.application_interface
where interface_code in ('WFO_HR_LIFECYCLE','WFO_CFG_PROCESS_TEMPLATE','WFO_HR_DOC_COMPLIANCE','WFO_MY_TASK','WFO_MY_RESUME','WFO_MY_PROFILE','WFO_TASKS','WFO_TEAM_APPROVAL','WFO_ATS_CANDIDATE')
order by 1;
