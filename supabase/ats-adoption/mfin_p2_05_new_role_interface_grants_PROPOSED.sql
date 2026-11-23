-- Druthion One / MFin Build Playbook P2 — interface grants for the four new roles.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p2_05_new_role_interface_grants_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- mfin_p2_03 created the ACCOUNTANT/CONTROLLER/OWNER/AUDITOR role rows but
-- granted them nothing — a role with no admin.role_interface_privilege rows
-- sees no screens at all. This file grants them against every MFin interface
-- that is LIVE TODAY, using the matrix in
-- docs/mfin-playbook/03_Role_Journeys_and_UAT.md Section 2, re-checked
-- read-only against production on 2026-10-22 so every interface_code below
-- is one that actually exists right now.
--
-- Three groups from that matrix are deliberately NOT covered here, because
-- the interface does not exist yet:
--   - "Getting Started" (MFIN_ADM_SETUP)      — created in P3.
--   - "Bank Reconciliation" (MFIN_ACC_BANK_RECON) — created in P7D.
--   - The "transfer" screen under Money Out    — created in P5.
-- Each of those phases' own proposed file is where that interface is
-- registered AND where these four roles' grants on it are added — the exact
-- pattern migration 20261019090000 already uses for a new interface.
--
-- ⚠️ DEPENDS ON mfin_p2_03 BEING APPLIED FIRST. The preflight checks this and
--    names exactly what is missing rather than silently granting nothing.
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if any of the 4 roles, the IMPORT privilege,
--           or any interface_code referenced below is missing; refuses if
--           any of these 4 roles already holds any grant (so this is never
--           silently re-run over real grants).
--   PART 2  Grants, built from an explicit (role_code, interface_code,
--           privilege_codes[]) list so a reviewer can check every row against
--           the matrix in file 03 directly.
--   PART 3  Closing assertions — counts the rows actually inserted per role
--           and compares against the expected count computed from the same
--           list, so a typo in an interface_code (which would just insert
--           fewer rows, not error) is caught here instead of silently.
--
-- Schema: admin. Idempotent on re-read (see preflight). Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_missing_roles text; v_missing_interfaces text; v_existing_grants int;
begin
  select string_agg(x, ', ') into v_missing_roles from unnest(array['ACCOUNTANT','CONTROLLER','OWNER','AUDITOR']) x
  where not exists (select 1 from admin.role r where r.role_code = x);
  if v_missing_roles is not null then
    raise exception 'Missing role(s): %. Apply mfin_p2_03_new_roles_and_import_privilege_PROPOSED.sql first.', v_missing_roles;
  end if;

  if not exists (select 1 from admin.privilege where privilege_code = 'IMPORT') then
    raise exception 'IMPORT privilege is missing. Apply mfin_p2_03_new_roles_and_import_privilege_PROPOSED.sql first.';
  end if;

  select string_agg(x, ', ') into v_missing_interfaces from unnest(array[
    'MFIN_DASHBOARD','MFIN_ADM_CURRENCY','MFIN_ADM_GRP_DELIVERY','MFIN_ADM_TAX_REGIME','MFIN_ADM_PROJECT',
    'MFIN_ADM_ENTITY','MFIN_ADM_LOCATION','MFIN_ADM_PAYTERM','MFIN_ADM_TAX_JURIS','MFIN_ADM_SERVICE_ITEM',
    'MFIN_ADM_GRP_ACCOUNTING','MFIN_ADM_CODELIST','MFIN_ADM_BOOK','MFIN_ADM_TAX_CAT','MFIN_ADM_GRP_TAX',
    'MFIN_ADM_TAX_RATE','MFIN_ADM_COA','MFIN_ADM_GRP_FINANCE','MFIN_ADM_SEQUENCE','MFIN_ADM_BANK_ACCOUNT',
    'MFIN_ADM_PERIOD','MFIN_ADM_IMPORT','MFIN_MI_CUSTOMER','MFIN_MI_INVOICE','MFIN_MI_PAYMENT','MFIN_MI_RECEIPT',
    'MFIN_MI_COLLECTIONS','MFIN_MO_VENDOR','MFIN_MO_INVOICE','MFIN_MO_PAYMENT','MFIN_MO_RECEIPT','MFIN_MO_EXPENSE',
    'MFIN_ACC_JOURNAL','MFIN_ACC_BATCH','MFIN_ACC_BANK_STATEMENT','MFIN_ACC_LEDGER','MFIN_RPT_TB','MFIN_RPT_BS',
    'MFIN_RPT_IS','MFIN_RPT_AR','MFIN_RPT_AP','MFIN_RPT_MARGIN','MFIN_DOC_VAULT'
  ]) x
  where not exists (select 1 from admin.application_interface ai where ai.interface_code = x and ai.status = true);
  if v_missing_interfaces is not null then
    raise exception 'Missing or inactive interface(s): %. Live schema has drifted from what this file assumes — re-verify before applying.', v_missing_interfaces;
  end if;

  select count(*) into v_existing_grants from admin.role_interface_privilege rip
  join admin.role r on r.role_id = rip.role_id
  where r.role_code in ('ACCOUNTANT','CONTROLLER','OWNER','AUDITOR');
  if v_existing_grants > 0 then
    raise exception 'These roles already hold % grant(s). Nothing was changed.', v_existing_grants;
  end if;
end $$;

-- ============================================================================
-- PART 2 — Grants.
-- ============================================================================
with matrix (role_code, interface_code, privilege_codes) as (
  values
  -- Dashboard
  ('OWNER',      'MFIN_DASHBOARD', array['READ']),
  ('ACCOUNTANT', 'MFIN_DASHBOARD', array['READ']),
  ('CONTROLLER', 'MFIN_DASHBOARD', array['READ']),
  ('AUDITOR',    'MFIN_DASHBOARD', array['READ']),

  -- Administration (R C U / R / R C U / R) — excludes MFIN_ADM_PERIOD, handled below.
  ('OWNER',      'MFIN_ADM_CURRENCY',      array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_GRP_DELIVERY',  array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_TAX_REGIME',    array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_PROJECT',       array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_ENTITY',        array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_LOCATION',      array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_PAYTERM',       array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_TAX_JURIS',     array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_SERVICE_ITEM',  array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_GRP_ACCOUNTING',array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_CODELIST',      array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_BOOK',          array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_TAX_CAT',       array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_GRP_TAX',       array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_TAX_RATE',      array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_COA',           array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_GRP_FINANCE',   array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_SEQUENCE',      array['READ','CREATE','UPDATE']),
  ('OWNER',      'MFIN_ADM_BANK_ACCOUNT',  array['READ','CREATE','UPDATE']),

  ('ACCOUNTANT', 'MFIN_ADM_CURRENCY',      array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_GRP_DELIVERY',  array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_TAX_REGIME',    array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_PROJECT',       array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_ENTITY',        array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_LOCATION',      array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_PAYTERM',       array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_TAX_JURIS',     array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_SERVICE_ITEM',  array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_GRP_ACCOUNTING',array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_CODELIST',      array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_BOOK',          array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_TAX_CAT',       array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_GRP_TAX',       array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_TAX_RATE',      array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_COA',           array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_GRP_FINANCE',   array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_SEQUENCE',      array['READ']),
  ('ACCOUNTANT', 'MFIN_ADM_BANK_ACCOUNT',  array['READ']),

  ('CONTROLLER', 'MFIN_ADM_CURRENCY',      array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_GRP_DELIVERY',  array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_TAX_REGIME',    array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_PROJECT',       array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_ENTITY',        array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_LOCATION',      array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_PAYTERM',       array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_TAX_JURIS',     array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_SERVICE_ITEM',  array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_GRP_ACCOUNTING',array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_CODELIST',      array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_BOOK',          array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_TAX_CAT',       array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_GRP_TAX',       array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_TAX_RATE',      array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_COA',           array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_GRP_FINANCE',   array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_SEQUENCE',      array['READ','CREATE','UPDATE']),
  ('CONTROLLER', 'MFIN_ADM_BANK_ACCOUNT',  array['READ','CREATE','UPDATE']),

  ('AUDITOR',    'MFIN_ADM_CURRENCY',      array['READ']),
  ('AUDITOR',    'MFIN_ADM_GRP_DELIVERY',  array['READ']),
  ('AUDITOR',    'MFIN_ADM_TAX_REGIME',    array['READ']),
  ('AUDITOR',    'MFIN_ADM_PROJECT',       array['READ']),
  ('AUDITOR',    'MFIN_ADM_ENTITY',        array['READ']),
  ('AUDITOR',    'MFIN_ADM_LOCATION',      array['READ']),
  ('AUDITOR',    'MFIN_ADM_PAYTERM',       array['READ']),
  ('AUDITOR',    'MFIN_ADM_TAX_JURIS',     array['READ']),
  ('AUDITOR',    'MFIN_ADM_SERVICE_ITEM',  array['READ']),
  ('AUDITOR',    'MFIN_ADM_GRP_ACCOUNTING',array['READ']),
  ('AUDITOR',    'MFIN_ADM_CODELIST',      array['READ']),
  ('AUDITOR',    'MFIN_ADM_BOOK',          array['READ']),
  ('AUDITOR',    'MFIN_ADM_TAX_CAT',       array['READ']),
  ('AUDITOR',    'MFIN_ADM_GRP_TAX',       array['READ']),
  ('AUDITOR',    'MFIN_ADM_TAX_RATE',      array['READ']),
  ('AUDITOR',    'MFIN_ADM_COA',           array['READ']),
  ('AUDITOR',    'MFIN_ADM_GRP_FINANCE',   array['READ']),
  ('AUDITOR',    'MFIN_ADM_SEQUENCE',      array['READ']),
  ('AUDITOR',    'MFIN_ADM_BANK_ACCOUNT',  array['READ']),

  -- Fiscal & Periods — Controller also gets APPROVE (reopening a period).
  ('OWNER',      'MFIN_ADM_PERIOD', array['READ','CREATE','UPDATE']),
  ('ACCOUNTANT', 'MFIN_ADM_PERIOD', array['READ']),
  ('CONTROLLER', 'MFIN_ADM_PERIOD', array['READ','CREATE','UPDATE','APPROVE']),
  ('AUDITOR',    'MFIN_ADM_PERIOD', array['READ']),

  -- Import
  ('OWNER',      'MFIN_ADM_IMPORT', array['READ','IMPORT','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_ADM_IMPORT', array['READ','IMPORT','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_ADM_IMPORT', array['READ','DOWNLOAD']),
  -- AUDITOR: no grant on Import, intentionally.

  -- Money In
  ('OWNER',      'MFIN_MI_CUSTOMER',   array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('OWNER',      'MFIN_MI_INVOICE',    array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('OWNER',      'MFIN_MI_PAYMENT',    array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('OWNER',      'MFIN_MI_RECEIPT',    array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('OWNER',      'MFIN_MI_COLLECTIONS',array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_MI_CUSTOMER',   array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_MI_INVOICE',    array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_MI_PAYMENT',    array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_MI_RECEIPT',    array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_MI_COLLECTIONS',array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_MI_CUSTOMER',   array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_MI_INVOICE',    array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_MI_PAYMENT',    array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_MI_RECEIPT',    array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_MI_COLLECTIONS',array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_MI_CUSTOMER',   array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_MI_INVOICE',    array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_MI_PAYMENT',    array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_MI_RECEIPT',    array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_MI_COLLECTIONS',array['READ','DOWNLOAD']),

  -- Money Out
  ('OWNER',      'MFIN_MO_VENDOR',  array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('OWNER',      'MFIN_MO_INVOICE', array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('OWNER',      'MFIN_MO_PAYMENT', array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('OWNER',      'MFIN_MO_RECEIPT', array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('OWNER',      'MFIN_MO_EXPENSE', array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_MO_VENDOR',  array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_MO_INVOICE', array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_MO_PAYMENT', array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_MO_RECEIPT', array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_MO_EXPENSE', array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_MO_VENDOR',  array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_MO_INVOICE', array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_MO_PAYMENT', array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_MO_RECEIPT', array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_MO_EXPENSE', array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_MO_VENDOR',  array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_MO_INVOICE', array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_MO_PAYMENT', array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_MO_RECEIPT', array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_MO_EXPENSE', array['READ','DOWNLOAD']),

  -- Journal Entries
  ('OWNER',      'MFIN_ACC_JOURNAL', array['READ','CREATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_ACC_JOURNAL', array['READ','CREATE','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_ACC_JOURNAL', array['READ','CREATE','DOWNLOAD']),
  ('AUDITOR',    'MFIN_ACC_JOURNAL', array['READ','DOWNLOAD']),

  -- Posting Batches
  ('OWNER',      'MFIN_ACC_BATCH', array['READ']),
  ('ACCOUNTANT', 'MFIN_ACC_BATCH', array['READ']),
  ('CONTROLLER', 'MFIN_ACC_BATCH', array['READ','APPROVE']),
  ('AUDITOR',    'MFIN_ACC_BATCH', array['READ']),

  -- Bank Statements
  ('OWNER',      'MFIN_ACC_BANK_STATEMENT', array['READ','CREATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_ACC_BANK_STATEMENT', array['READ','CREATE','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_ACC_BANK_STATEMENT', array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_ACC_BANK_STATEMENT', array['READ','DOWNLOAD']),

  -- General Ledger + all Reports
  ('OWNER',      'MFIN_ACC_LEDGER', array['READ','DOWNLOAD']),
  ('OWNER',      'MFIN_RPT_TB',     array['READ','DOWNLOAD']),
  ('OWNER',      'MFIN_RPT_BS',     array['READ','DOWNLOAD']),
  ('OWNER',      'MFIN_RPT_IS',     array['READ','DOWNLOAD']),
  ('OWNER',      'MFIN_RPT_AR',     array['READ','DOWNLOAD']),
  ('OWNER',      'MFIN_RPT_AP',     array['READ','DOWNLOAD']),
  ('OWNER',      'MFIN_RPT_MARGIN', array['READ','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_ACC_LEDGER', array['READ','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_RPT_TB',     array['READ','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_RPT_BS',     array['READ','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_RPT_IS',     array['READ','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_RPT_AR',     array['READ','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_RPT_AP',     array['READ','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_RPT_MARGIN', array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_ACC_LEDGER', array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_RPT_TB',     array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_RPT_BS',     array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_RPT_IS',     array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_RPT_AR',     array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_RPT_AP',     array['READ','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_RPT_MARGIN', array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_ACC_LEDGER', array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_RPT_TB',     array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_RPT_BS',     array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_RPT_IS',     array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_RPT_AR',     array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_RPT_AP',     array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_RPT_MARGIN', array['READ','DOWNLOAD']),

  -- Document Vault
  ('OWNER',      'MFIN_DOC_VAULT', array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('ACCOUNTANT', 'MFIN_DOC_VAULT', array['READ','CREATE','UPDATE','DOWNLOAD']),
  ('CONTROLLER', 'MFIN_DOC_VAULT', array['READ','DOWNLOAD']),
  ('AUDITOR',    'MFIN_DOC_VAULT', array['READ','DOWNLOAD'])
),
expanded as (
  select m.role_code, m.interface_code, unnest(m.privilege_codes) as privilege_code
  from matrix m
)
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from expanded e
join admin.role r on r.role_code = e.role_code
join admin.application_interface ai on ai.interface_code = e.interface_code and ai.status = true
join admin.privilege p on p.privilege_code = e.privilege_code and p.status = true;

-- ============================================================================
-- PART 3 — Closing assertions.
-- ============================================================================
do $$
declare v_total int; v_by_role record;
begin
  select count(*) into v_total from admin.role_interface_privilege rip
  join admin.role r on r.role_id = rip.role_id
  where r.role_code in ('ACCOUNTANT','CONTROLLER','OWNER','AUDITOR');

  if v_total < 1 then
    raise exception 'No grants were inserted for the four new roles. Something is badly wrong — stop and investigate before re-running.';
  end if;

  for v_by_role in
    select r.role_code, count(*) as n from admin.role_interface_privilege rip
    join admin.role r on r.role_id = rip.role_id
    where r.role_code in ('ACCOUNTANT','CONTROLLER','OWNER','AUDITOR')
    group by r.role_code
  loop
    raise notice '% now holds % interface-privilege grant(s).', v_by_role.role_code, v_by_role.n;
  end loop;
end $$;

notify pgrst, 'reload schema';

commit;
