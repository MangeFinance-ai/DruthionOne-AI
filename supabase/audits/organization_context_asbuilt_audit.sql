-- Organization-context reconciliation — live schema audit.
--
-- ============================================================================
-- WHAT THIS IS AND WHY IT EXISTS
-- ============================================================================
-- READ-ONLY. It creates nothing, changes nothing, and touches no row of data.
-- Every statement reads a system catalog or an information_schema view.
--
-- A live-schema check via the PostgREST OpenAPI endpoint (Accept:
-- application/openapi+json), done without database credentials, already found
-- that most of the multi-organization backend described in the "Druthion One
-- multi-organization access" design prompt already exists live and is NOT
-- reflected in any file under supabase/migrations/:
--
--   user_organization, user_context, organization_role, role_application,
--   role.application_id, role.organization_id, and roughly 45 RPC functions
--   including fn_switch_organization, fn_switch_application,
--   fn_effective_interface_privileges, fn_has_interface_privilege_in_org,
--   fn_role_assignable_in, fn_role_grants_scope_ok, fn_is_confirmed_administrator,
--   fn_start_impersonation_session / fn_end_impersonation_session /
--   fn_impersonation_scope, fn_bootstrap_register_administrator,
--   fn_platform_initialized, and the whole fn_mfin_* tenant-alignment family
--   (fn_mfin_assert_entity_alignment, fn_mfin_assert_tenant_fk,
--   fn_mfin_org_of_ar_invoice / _ap_invoice / _chart_of_accounts /
--   _fiscal_calendar / _fiscal_year / _payment_allocation / _receipt_allocation /
--   _tax_rate / _tax_regime, and more).
--
-- The OpenAPI endpoint exposes table/column shape (types, nullability,
-- defaults, FK targets by description text) but NOT RLS policy predicates,
-- trigger bodies, CHECK constraint expressions, or function source. Writing
-- "as-built" migrations for those without seeing the real text would mean
-- inventing plausible-looking authorization logic for a live financial system
-- and presenting it as fact -- exactly what this project's own instructions
-- (CLAUDE.md, and the design prompt itself: "Do not fake a production-ready
-- migration") say not to do. This audit exists to get the real text first.
--
-- HOW TO RUN
--   psql "<session pooler connection string>" -f organization_context_asbuilt_audit.sql
-- or paste each section into the Supabase SQL Editor and copy back the single
-- JSON cell each section returns (every section is one row, one JSON column,
-- specifically so it is easy to copy/paste back in full).
--
-- Nothing here needs elevated privileges beyond what the SQL Editor's default
-- role already has for reading catalogs in your own project.


-- ============================================================================
-- SECTION 1 -- Every table/view in druthion_test not covered by a migration
-- file in this repo, with columns, defaults, and RLS enabled/policy count.
-- ============================================================================
select json_agg(row_to_json(t) order by t.table_name, t.ordinal_position) as section_1_columns_and_rls
from (
  select
    c.table_name,
    c.ordinal_position,
    c.column_name,
    c.data_type,
    c.udt_name,
    c.is_nullable,
    c.column_default,
    cls.relrowsecurity as rls_enabled,
    cls.relforcerowsecurity as rls_forced,
    (select count(*) from pg_policies p where p.schemaname = 'druthion_test' and p.tablename = c.table_name) as policy_count
  from information_schema.columns c
  join pg_class cls on cls.relname = c.table_name
  join pg_namespace n on n.oid = cls.relnamespace and n.nspname = 'druthion_test'
  where c.table_schema = 'druthion_test'
    and c.table_name in (
      'user_organization', 'user_context', 'organization_role', 'role_application',
      'role', 'organization_application', 'acl_restore_point', 'password_admin_audit',
      'organization_theme_settings', 'themes'
    )
) t;

-- ============================================================================
-- SECTION 2 -- Every constraint (PK/FK/UNIQUE/CHECK) on those same tables,
-- with the actual expression text via pg_get_constraintdef.
-- ============================================================================
select json_agg(row_to_json(t) order by t.table_name, t.constraint_name) as section_2_constraints
from (
  select
    rel.relname as table_name,
    con.conname as constraint_name,
    con.contype as constraint_type,
    pg_get_constraintdef(con.oid) as definition
  from pg_constraint con
  join pg_class rel on rel.oid = con.conrelid
  join pg_namespace n on n.oid = rel.relnamespace
  where n.nspname = 'druthion_test'
    and rel.relname in (
      'user_organization', 'user_context', 'organization_role', 'role_application',
      'role', 'organization_application'
    )
) t;

-- ============================================================================
-- SECTION 3 -- Every index on those same tables, with definition text.
-- ============================================================================
select json_agg(row_to_json(t) order by t.tablename, t.indexname) as section_3_indexes
from (
  select tablename, indexname, indexdef
  from pg_indexes
  where schemaname = 'druthion_test'
    and tablename in (
      'user_organization', 'user_context', 'organization_role', 'role_application',
      'role', 'organization_application'
    )
) t;

-- ============================================================================
-- SECTION 4 -- Every RLS policy on those same tables, full predicate text.
-- ============================================================================
select json_agg(row_to_json(t) order by t.tablename, t.policyname) as section_4_policies
from (
  select schemaname, tablename, policyname, permissive, roles, cmd, qual, with_check
  from pg_policies
  where schemaname = 'druthion_test'
    and tablename in (
      'user_organization', 'user_context', 'organization_role', 'role_application',
      'role', 'organization_application'
    )
) t;

-- ============================================================================
-- SECTION 5 -- Every trigger on those same tables, full definition text.
-- ============================================================================
select json_agg(row_to_json(t) order by t.table_name, t.trigger_name) as section_5_triggers
from (
  select
    rel.relname as table_name,
    trg.tgname as trigger_name,
    pg_get_triggerdef(trg.oid) as definition
  from pg_trigger trg
  join pg_class rel on rel.oid = trg.tgrelid
  join pg_namespace n on n.oid = rel.relnamespace
  where n.nspname = 'druthion_test'
    and not trg.tgisinternal
    and rel.relname in (
      'user_organization', 'user_context', 'organization_role', 'role_application',
      'role', 'organization_application'
    )
) t;

-- ============================================================================
-- SECTION 6 -- Full source of every function in druthion_test whose name
-- suggests it belongs to the organization-context / effective-access /
-- impersonation / bootstrap / MFIN-tenant-alignment surface discovered live.
-- Widened with a name-pattern match rather than an exact list, in case there
-- are more of these than the ones already seen through the exposed RPC list.
-- ============================================================================
select json_agg(row_to_json(t) order by t.function_name) as section_6_function_bodies
from (
  select
    p.proname as function_name,
    pg_get_function_identity_arguments(p.oid) as arguments,
    pg_get_functiondef(p.oid) as definition
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'druthion_test'
    and (
      p.proname ~ '^fn_(switch|effective|has_|role_|is_confirmed|assign|remove|create_role|save_role|sync_role|impersonation|start_impersonation|end_impersonation|bootstrap|platform|caller|current_user|can_view|is_active|mfin_org_of|mfin_assert|update_own)'
      or p.proname in ('current_active_organization_id', 'current_user_id', 'is_current_user_admin')
    )
) t;

-- ============================================================================
-- SECTION 7 -- Table privilege grants (not RLS -- the coarser GRANT layer)
-- for the same tables, to confirm which roles (anon/authenticated/service_role)
-- can reach them at all before RLS is even evaluated.
-- ============================================================================
select json_agg(row_to_json(t) order by t.table_name, t.grantee, t.privilege_type) as section_7_grants
from (
  select table_name, grantee, privilege_type
  from information_schema.role_table_grants
  where table_schema = 'druthion_test'
    and table_name in (
      'user_organization', 'user_context', 'organization_role', 'role_application',
      'role', 'organization_application'
    )
) t;

-- ============================================================================
-- SECTION 8 -- Sanity cross-check: does the migration ledger in this repo
-- already know about any of this? (Answers "was this ever migrated and just
-- not committed" vs. "was this ever migrated at all", if the project keeps a
-- migrations history table -- Supabase's own tooling normally does, in a
-- different schema, so this is best-effort and may return nothing.)
-- ============================================================================
select json_agg(row_to_json(t) order by t.version) as section_8_migration_ledger
from (
  select *
  from supabase_migrations.schema_migrations
  order by version desc
  limit 50
) t;
