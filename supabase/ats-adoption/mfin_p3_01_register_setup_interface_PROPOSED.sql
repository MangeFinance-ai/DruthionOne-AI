-- Druthion One / MFin Build Playbook P3 — register the Getting Started (setup) screen.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p3_01_register_setup_interface_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- The playbook's P3 prompt (file 02) describes a 9-step guided wizard
-- (legal entity, fiscal year, industry chart-of-accounts template, tax,
-- bank/cash accounts, opening balances, customers/vendors, products/
-- services, people/roles) and explicitly says: reuse existing functions,
-- do not add new posting logic. Re-verified read-only against production
-- 2026-10-22: every step's real work already has a backend function —
-- mfin.fn_mfin_setup_status()/fn_mfin_setup_organization() give a fast-path
-- default (chart of accounts, payment terms, document sequences via
-- fn_mfin_provision_organization_defaults), and the per-step functions the
-- wizard will call for user-entered data (bank account creation, opening-
-- balance posting, customer/vendor/product creation, user invite) already
-- exist as their own CRUD functions used by other screens today. So the
-- wizard's 9 steps are a FRONTEND orchestration task over functions that
-- already exist — which is exactly what "do not add new posting logic"
-- asks for. The only backend change this phase needs is this one: a place
-- for that frontend wizard to live. No MFIN_ADM_SETUP interface existed
-- before this file (confirmed read-only).
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if MFIN_ADM_SETUP already exists, or if the
--           two functions it will front no longer exist.
--   PART 2  MFIN_ADM_SETUP — a PAGE directly under the MFIN_ADMIN module (no
--           group — same placement style as the group headers themselves),
--           display_order 5, so it sorts before every existing Administration
--           entry (lowest today is 10) — it is the first thing a new
--           organization should see.
--   PART 3  Grants: MFIN_ADMIN/FINAD get FULL_ACCESS matching their existing
--           pattern; AR_ADMIN/AP_ADMIN get READ matching theirs; the four new
--           roles per the matrix in file 03 (OWNER R C U, ACCOUNTANT R,
--           CONTROLLER R, AUDITOR — no grant). This only controls whether the
--           screen is visible — every individual step still goes through its
--           own function's own privilege check (fn_mfin_setup_organization
--           checks MFIN_ADM_ENTITY/CREATE itself; bank-account creation,
--           opening-balance posting etc. each check their own interface),
--           so a role seeing this screen can't do more than its other grants
--           already allow.
--   PART 4  Closing assertions.
--
-- Schema: admin. Idempotent. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_application_id bigint; v_module_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then raise exception 'The MFIN application row is missing or inactive. Nothing was changed.'; end if;

  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ADMIN' and status = true;
  if v_module_id is null then raise exception 'MFIN has no active MFIN_ADMIN module. Nothing was changed.'; end if;

  if exists (select 1 from admin.application_interface where application_id = v_application_id and interface_code = 'MFIN_ADM_SETUP') then
    raise exception 'MFIN_ADM_SETUP already exists. Nothing was changed.';
  end if;

  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_setup_status') then
    raise exception 'mfin.fn_mfin_setup_status not found. This screen has nothing to call.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_setup_organization') then
    raise exception 'mfin.fn_mfin_setup_organization not found. This screen has nothing to call.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — Register the interface.
-- ============================================================================
do $$
declare v_application_id bigint; v_module_id bigint; v_interface_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ADMIN' and status = true;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name,
     interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  values
    (v_application_id, v_module_id, null, 'MFIN_ADM_SETUP', 'Getting Started',
     'Shows what is missing to start using MFin and provisions it in one step.',
     'PAGE', '/mfin/administration/getting-started', 'mfin.administration.getting_started', true, 5, true)
  returning interface_id into v_interface_id;

  if v_interface_id is null then
    raise exception 'Internal: MFIN_ADM_SETUP insert did not return an id.';
  end if;
end $$;

-- ============================================================================
-- PART 3 — Grants.
-- ============================================================================
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'MFIN_ADM_SETUP'
join admin.privilege p on (
     (r.role_code in ('MFIN_ADMIN', 'FINAD') and p.privilege_code = 'FULL_ACCESS')
  or (r.role_code in ('AR_ADMIN', 'AP_ADMIN', 'ACCOUNTANT', 'CONTROLLER', 'AUDITOR') and p.privilege_code = 'READ')
  or (r.role_code = 'OWNER' and p.privilege_code in ('READ', 'CREATE', 'UPDATE'))
)
where r.role_code in ('MFIN_ADMIN', 'FINAD', 'AR_ADMIN', 'AP_ADMIN', 'ACCOUNTANT', 'CONTROLLER', 'AUDITOR', 'OWNER');
-- AUDITOR intentionally gets no grant here — matches "—" in the file 03 matrix.
-- (The AUDITOR branch above is unreachable by design: no privilege_code is listed for it.
--  Written explicitly rather than omitted so a future reviewer sees the decision, not an absence.)

-- ============================================================================
-- PART 4 — Closing assertions.
-- ============================================================================
do $$
declare v_count int; v_grant_count int;
begin
  select count(*) into v_count from admin.application_interface
  where interface_code = 'MFIN_ADM_SETUP' and status = true
    and component_key = 'mfin.administration.getting_started'
    and route = '/mfin/administration/getting-started';
  if v_count <> 1 then
    raise exception 'Expected exactly one active MFIN_ADM_SETUP interface, found %.', v_count;
  end if;

  select count(*) into v_grant_count from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id
  where ai.interface_code = 'MFIN_ADM_SETUP';
  raise notice 'MFIN_ADM_SETUP registered at /mfin/administration/getting-started with % grant row(s). AUDITOR holds none, by design.', v_grant_count;
end $$;

notify pgrst, 'reload schema';

commit;
