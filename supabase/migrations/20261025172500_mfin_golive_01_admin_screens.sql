-- Druthion One / MFin go-live 01 — MFIN_ADMIN holders in the go-live organizations get the MFIN screens they are missing.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_golive_01_admin_screens_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_golive_01_admin_screens_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_golive_01_admin_screens_TEST.sql
-- Read-only "who is missing what": supabase/ats-adoption/mfin_golive_admin_screens_missing_QUERY.sql (run it FIRST)
--
-- ⚠️ SQL EDITOR: it creates one table (the ledger), with RLS enabled here. If it offers "Run and enable RLS", either is fine.
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- SCOPE (owner, 2026-10-26)
-- ============================================================================
-- Organizations: 178 DTS LLC, 179 DTS LLC AZ, 180 Amazon, 181 DTS PVT LTD, 220 DTSPrime. NOT 221 Zappos, NOT 224 Northwind.
-- Users: every user who holds MFIN_ADMIN in that organization (an active user_role row with that role there).
-- Screens: the eight navigable MFIN screens they are missing today (owner's reviewer):
--   MFIN_ACC_BANK_RECON, MFIN_ACC_BANK_STATEMENT, MFIN_ACC_TRANSFER, MFIN_ADM_BANK_ACCOUNT, MFIN_ADM_SETUP,
--   MFIN_MI_STATEMENT, MFIN_MO_STATEMENT, MFIN_MI_RECURRING_INVOICE.
-- For each (user, organization, screen) with no ACTIVE MFIN_ADMIN user_role row yet: one new active row.
--
-- ============================================================================
-- HOW — the platform's own assignment rules
-- ============================================================================
-- The INSERT is the one the platform's role-sync uses (20261007140000: same columns; interface, module and application
-- active; the application provisioned to the organization; the role enabled for the application; the role holding an
-- active ALLOW grant on the interface; admin.fn_is_valid_user_role_assignment true; no active row already there).
-- Every row then also passes trg_validate_user_role_assignment and the other user_role triggers on insert.
-- That function itself is not called: it needs a signed-in administrator, it acts on every organization where the role
-- is held (221 and 224 included), and it deletes rows.
-- assigned_by_auth_user_id = auth.uid(), as there — NULL in the SQL Editor; the ledger records who ran it.
--
-- NOT touched: role_interface_privilege (MFIN_ADMIN must already hold valid own-application grants on all eight —
-- the preflight refuses otherwise), and every existing user_role row (an inactive row for the same screen is left as it
-- is; a new active row is added beside it). The postcheck proves both.
--
-- LOCKING: user_role and role_interface_privilege are locked SHARE ROW EXCLUSIVE before the preflight reads them, so
-- no assignment or grant can change between the checks and the insert. Reads continue.
--
-- Schemas: admin (rows), mfin (ledger). Transactional.

begin;

lock table admin.user_role, admin.role_interface_privilege in share row exclusive mode;

create temporary table c_orgs (organization_id bigint primary key) on commit drop;
insert into c_orgs values (178), (179), (180), (181), (220);
create temporary table c_screens (interface_code text primary key) on commit drop;
insert into c_screens values ('MFIN_ACC_BANK_RECON'), ('MFIN_ACC_BANK_STATEMENT'), ('MFIN_ACC_TRANSFER'), ('MFIN_ADM_BANK_ACCOUNT'),
  ('MFIN_ADM_SETUP'), ('MFIN_MI_STATEMENT'), ('MFIN_MO_STATEMENT'), ('MFIN_MI_RECURRING_INVOICE');

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_role bigint; v_bad text; v_n int; v_list text;
begin
  if to_regclass('mfin.user_role_assignment_ledger') is not null then
    raise exception 'go-live 01 preflight: already applied (mfin.user_role_assignment_ledger exists). Nothing was changed.';
  end if;
  if exists (select 1 from c_orgs where organization_id in (221, 224)) then
    raise exception 'go-live 01 preflight: 221 and 224 are out of scope. Nothing was changed.';
  end if;
  select string_agg(c.organization_id::text, ', ') into v_bad from c_orgs c
  where not exists (select 1 from admin.organization o where o.organization_id = c.organization_id and o.status);
  if v_bad is not null then raise exception 'go-live 01 preflight: organization(s) % missing or inactive. Nothing was changed.', v_bad; end if;

  select r.role_id into v_role from admin.role r where r.role_code::text = 'MFIN_ADMIN' and r.status;
  if v_role is null or (select count(*) from admin.role where role_code::text = 'MFIN_ADMIN') <> 1 then
    raise exception 'go-live 01 preflight: expected exactly one active MFIN_ADMIN role. Nothing was changed.';
  end if;
  perform set_config('golive01.role', v_role::text, true);

  -- Every screen: exists, MFIN's, active, navigable, in an active module and application.
  select string_agg(s.interface_code || ' (' || case
           when ai.interface_id is null then 'does not exist'
           when a.application_code::text is distinct from 'MFIN' then 'not an MFIN screen'
           when not ai.status then 'inactive'
           when not ai.is_navigable then 'not navigable'
           when not coalesce(am.status, false) then 'its module is inactive'
           else 'its application is inactive' end || ')', '; ' order by s.interface_code) into v_bad
  from c_screens s
  left join admin.application_interface ai on ai.interface_code = s.interface_code
  left join admin.application a on a.application_id = ai.application_id
  left join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id
  where ai.interface_id is null or a.application_code::text is distinct from 'MFIN' or not ai.status or not ai.is_navigable
     or not coalesce(am.status, false) or not a.status;
  if v_bad is not null then raise exception 'go-live 01 preflight: screen(s) not assignable: %. Nothing was changed.', v_bad; end if;

  -- MFIN_ADMIN must already hold a valid own-application grant on each (C16-5 removed only cross-application grants).
  select string_agg(s.interface_code, ', ' order by s.interface_code) into v_bad
  from c_screens s join admin.application_interface ai on ai.interface_code = s.interface_code
  where not exists (select 1 from admin.role_interface_privilege rip
                    where rip.role_id = v_role and rip.interface_id = ai.interface_id and rip.status and rip.effect = 'ALLOW')
     or not admin.fn_is_valid_role_interface(v_role, ai.interface_id);
  if v_bad is not null then
    raise exception 'go-live 01 preflight: MFIN_ADMIN has no valid active ALLOW grant on: %. This file does not grant; register the grant first. Nothing was changed.', v_bad;
  end if;

  -- The rows to add.
  create temporary table c_target on commit drop as
  select h.auth_user_id, h.organization_id, v_role as role_id, ai.application_id, ai.module_id, ai.interface_id, ai.interface_code::text as interface_code,
         admin.fn_is_valid_user_role_assignment(h.auth_user_id, v_role, h.organization_id, ai.application_id, ai.module_id, ai.interface_id) as valid,
         admin.fn_auth_account_usable(h.auth_user_id) as account_usable,
         exists (select 1 from admin.user_organization uo where uo.auth_user_id = h.auth_user_id and uo.organization_id = h.organization_id and uo.status) as member,
         exists (select 1 from admin.organization_role oro where oro.organization_id = h.organization_id and oro.role_id = v_role and oro.status) as role_enabled,
         exists (select 1 from admin.organization_application oa where oa.organization_id = h.organization_id and oa.application_id = ai.application_id and oa.status) as app_provisioned,
         exists (select 1 from admin.role_application ra where ra.role_id = v_role and ra.application_id = ai.application_id and ra.status) as role_has_app
  from (select distinct ur.auth_user_id, ur.organization_id from admin.user_role ur
        where ur.role_id = v_role and ur.status and ur.organization_id in (select organization_id from c_orgs)) h
  cross join c_screens s
  join admin.application_interface ai on ai.interface_code = s.interface_code
  where not exists (select 1 from admin.user_role ex where ex.auth_user_id = h.auth_user_id and ex.organization_id = h.organization_id
                    and ex.role_id = v_role and ex.interface_id = ai.interface_id and ex.status);

  -- Any row the platform's rules would refuse stops the file, naming the user, organization, screen and why.
  select string_agg(format('%s in org %s → %s (%s)', auth_user_id, organization_id, interface_code,
           concat_ws(', ', case when not account_usable then 'account not usable' end, case when not member then 'no active membership' end,
                     case when not role_enabled then 'MFIN_ADMIN not enabled for the organization' end,
                     case when not app_provisioned then 'MFIN not provisioned to the organization' end,
                     case when not role_has_app then 'MFIN_ADMIN not enabled for MFIN' end)), '; ' order by organization_id, auth_user_id, interface_code)
    into v_bad from c_target where valid is not true;
  if v_bad is not null then
    raise exception 'go-live 01 preflight: these assignments would be refused by fn_is_valid_user_role_assignment: %. Nothing was changed.', v_bad;
  end if;

  select count(*) into v_n from c_target;
  if v_n = 0 then raise exception 'go-live 01 preflight: nothing to add — every MFIN_ADMIN holder already has all eight screens. Nothing was changed.'; end if;
  select string_agg(format('org %s, %s: %s', organization_id, auth_user_id, screens), ' | ' order by organization_id, auth_user_id) into v_list
  from (select organization_id, auth_user_id, string_agg(interface_code, ', ' order by interface_code) as screens from c_target group by 1, 2) x;
  raise notice 'go-live 01: adding % row(s): %', v_n, v_list;

  -- Fingerprints for the postcheck: every existing user_role row, every grant.
  perform set_config('golive01.ur_before', (select md5(coalesce(string_agg(ur::text, '|' order by ur.user_role_id), '')) from admin.user_role ur), true);
  perform set_config('golive01.rip_before', (select md5(coalesce(string_agg(rip::text, '|' order by rip.role_interface_privilege_id), '')) from admin.role_interface_privilege rip), true);
  perform set_config('golive01.target', v_n::text, true);
end $$;

-- ============================================================================
-- PART 2 — The ledger.
-- ============================================================================
create table mfin.user_role_assignment_ledger (
  change_code      text        not null,
  user_role_id     bigint      not null,
  auth_user_id     uuid        not null,
  organization_id  bigint      not null,
  role_id          bigint      not null,
  application_id   bigint      not null,
  module_id        bigint      not null,
  interface_id     bigint      not null,
  interface_code   text        not null,
  inserted_at      timestamptz not null default now(),
  inserted_by      text        not null default current_user,
  primary key (change_code, user_role_id)
);
comment on table mfin.user_role_assignment_ledger is
  'Which user_role rows a proposed file inserted, so its rollback removes exactly those (go-live 01). Internal: no client access.';
alter table mfin.user_role_assignment_ledger enable row level security;
revoke all on table mfin.user_role_assignment_ledger from public, anon, authenticated;

-- ============================================================================
-- PART 3 — Assign (the platform's insert), and record each row.
-- ============================================================================
with ins as (
  insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by_auth_user_id)
  select t.auth_user_id, t.role_id, t.organization_id, t.application_id, t.module_id, t.interface_id, true, auth.uid()
  from c_target t
  join admin.application_interface ai on ai.interface_id = t.interface_id and ai.status
  join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status
  join admin.application a on a.application_id = ai.application_id and a.status
  join admin.organization_application oa on oa.organization_id = t.organization_id and oa.application_id = ai.application_id and oa.status
  join admin.role_application ra on ra.role_id = t.role_id and ra.application_id = ai.application_id and ra.status
  where exists (select 1 from admin.role_interface_privilege rip where rip.role_id = t.role_id and rip.interface_id = t.interface_id
                and rip.status and rip.effect = 'ALLOW')
    and admin.fn_is_valid_user_role_assignment(t.auth_user_id, t.role_id, t.organization_id, ai.application_id, ai.module_id, ai.interface_id)
    and not exists (select 1 from admin.user_role ex where ex.auth_user_id = t.auth_user_id and ex.organization_id = t.organization_id
                    and ex.role_id = t.role_id and ex.interface_id = t.interface_id and ex.status)
  returning user_role_id, auth_user_id, organization_id, role_id, application_id, module_id, interface_id
)
insert into mfin.user_role_assignment_ledger (change_code, user_role_id, auth_user_id, organization_id, role_id, application_id, module_id, interface_id, interface_code)
select 'GOLIVE-01', i.user_role_id, i.auth_user_id, i.organization_id, i.role_id, i.application_id, i.module_id, i.interface_id, ai.interface_code::text
from ins i join admin.application_interface ai on ai.interface_id = i.interface_id;

-- ============================================================================
-- PART 4 — Postcheck.
-- ============================================================================
do $$
declare v_n int; v_left int;
begin
  select count(*) into v_n from mfin.user_role_assignment_ledger l join admin.user_role ur using (user_role_id)
  where l.change_code = 'GOLIVE-01' and ur.status;
  if v_n::text <> current_setting('golive01.target') then
    raise exception 'go-live 01 postcheck: % active row(s) recorded, expected %.', v_n, current_setting('golive01.target');
  end if;
  if exists (select 1 from mfin.user_role_assignment_ledger where organization_id not in (178, 179, 180, 181, 220)) then
    raise exception 'go-live 01 postcheck: a row outside the go-live organizations.';
  end if;
  select count(*) into v_left from c_target t
  where not exists (select 1 from admin.user_role ur where ur.auth_user_id = t.auth_user_id and ur.organization_id = t.organization_id
                    and ur.role_id = t.role_id and ur.interface_id = t.interface_id and ur.status);
  if v_left <> 0 then raise exception 'go-live 01 postcheck: % target(s) still missing.', v_left; end if;
  if (select md5(coalesce(string_agg(ur::text, '|' order by ur.user_role_id), '')) from admin.user_role ur
      where ur.user_role_id not in (select user_role_id from mfin.user_role_assignment_ledger where change_code = 'GOLIVE-01'))
     <> current_setting('golive01.ur_before') then
    raise exception 'go-live 01 postcheck: an existing user_role row changed.';
  end if;
  if (select md5(coalesce(string_agg(rip::text, '|' order by rip.role_interface_privilege_id), '')) from admin.role_interface_privilege rip)
     <> current_setting('golive01.rip_before') then
    raise exception 'go-live 01 postcheck: role_interface_privilege changed.';
  end if;
  if has_table_privilege('authenticated', 'mfin.user_role_assignment_ledger', 'select') then
    raise exception 'go-live 01 postcheck: the ledger must not be readable by authenticated.';
  end if;
  raise notice 'go-live 01 applied: % MFIN_ADMIN screen assignment(s) added in the go-live organizations; no existing row or grant changed.', v_n;
end $$;

notify pgrst, 'reload schema';

commit;
