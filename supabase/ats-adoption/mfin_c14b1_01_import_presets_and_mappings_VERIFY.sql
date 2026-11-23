-- Read-only verify for mfin_c14b1_01_import_presets_and_mappings_PROPOSED.sql. Selects only.
-- Query 0 runs before or after applying; 1-6 read what C14b-1 creates, so they only work afterwards.

-- 0. Who may read (READ or FULL_ACCESS) and who may save mappings (IMPORT) on MFIN_ADM_IMPORT, per organization (180, 221).
select ur.organization_id, ur.auth_user_id, string_agg(distinct r.role_code::text, ',') as roles,
       bool_or(p.privilege_code::text in ('READ', 'FULL_ACCESS')) as can_read_presets_and_mappings,
       bool_or(p.privilege_code::text = 'IMPORT') as can_save_mappings
from admin.user_role ur
join admin.role r on r.role_id = ur.role_id
join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code = 'MFIN_ADM_IMPORT'
join admin.role_interface_privilege rip on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id and rip.status and rip.effect = 'ALLOW'
join admin.privilege p on p.privilege_id = rip.privilege_id
where ur.status and ur.organization_id in (180, 221)
group by 1, 2 order by 1, 4 desc, 3;

-- ── After applying ─────────────────────────────────────────────────────────

-- 1. Functions: SECURITY DEFINER, fixed search_path; the five RPCs for authenticated, helpers for nobody.
select p.oid::regprocedure as signature, p.prosecdef as security_definer, p.proconfig,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'mfin' and (p.proname like 'fn_mfin_import_mapping%' or p.proname in ('fn_mfin_import_template', 'fn_mfin_import_presets',
      'fn_mfin_guard_import_mapping_shape', 'fn_mfin_guard_import_mapping_no_delete'))
order by 1;

-- 2. Tables: RLS, policies, client privileges (expect rls true, SELECT only).
select c.relname, c.relrowsecurity as rls, (select count(*) from pg_policies p where p.schemaname = 'mfin' and p.tablename = c.relname) as policies,
       has_table_privilege('authenticated', c.oid, 'select') as auth_select, has_table_privilege('authenticated', c.oid, 'insert') as auth_insert,
       has_table_privilege('authenticated', c.oid, 'update') as auth_update, has_table_privilege('anon', c.oid, 'select') as anon_select
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'mfin' and c.relname in ('import_preset', 'import_mapping');

-- 3. Presets: each passes the shape check (problems empty) and maps every field of its record type.
--    A preset whose fields_mapped < spec_fields was written for an older field spec.
select p.preset_code, p.source_system, p.import_type, p.confidence, p.status,
       (select count(*) from jsonb_object_keys(p.mapping)) as fields_mapped,
       (select count(*) from mfin.fn_mfin_import_field_spec(p.import_type)) as spec_fields,
       mfin.fn_mfin_import_mapping_problems(p.import_type, p.mapping, p.transforms) as problems
from mfin.import_preset p order by p.source_system, p.import_type;

-- 4. Saved mappings per organization, record type and status; and any saved mapping that no longer passes the
--    shape check (for example after the field spec changed). Expect no rows in the second query.
select organization_id, import_type, status, count(*) as mappings, max(version) as highest_version
from mfin.import_mapping group by 1, 2, 3 order by 1, 2, 3;
select m.organization_id, m.import_type, m.mapping_name, m.version,
       mfin.fn_mfin_import_mapping_problems(m.import_type, m.mapping, m.transforms) as problems
from mfin.import_mapping m
where m.status = 'ACTIVE' and cardinality(mfin.fn_mfin_import_mapping_problems(m.import_type, m.mapping, m.transforms)) > 0;

-- 5. The template the screen downloads, per record type: the field spec's columns in its own order.
select t.import_type, string_agg(s.field_key || case when s.required then '*' else '' end, ', ' order by s.o) as columns_required_starred
from unnest(array['customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap']) as t(import_type)
cross join lateral mfin.fn_mfin_import_field_spec(t.import_type) with ordinality as s(field_key, required, max_length, kind, o)
group by 1 order by 1;

-- 6. The mapping audit trail, newest first.
select organization_id, occurred_at, event_type, entity_id as mapping_id, actor, detail
from mfin.audit_event where event_type in ('IMPORT_MAPPING_SAVED', 'IMPORT_MAPPING_DELETED')
order by occurred_at desc limit 100;
