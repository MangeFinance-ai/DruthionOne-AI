-- Druthion One / MFin C16-5 — switch off the dormant cross-application grants of ADMIN, HRADMIN and WFO_ADMIN.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c16_5_01_dormant_cross_app_grants_off_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c16_5_01_dormant_cross_app_grants_off_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c16_5_01_dormant_cross_app_grants_off_TEST.sql
--
-- ⚠️ SQL EDITOR: it creates one table (the ledger), with RLS enabled here. If it offers "Run and enable RLS", either is fine.
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
-- ⚠️ OWNER'S EXCEPTION (2026-10-25) to the WFO rule "never change roles, grants or admin.role_interface_privilege rows",
--    for EXACTLY these rows: ADMIN's 367, HRADMIN's 1 and WFO_ADMIN's 1 active ALLOW grants that fail
--    admin.fn_is_valid_role_interface and that no active user_role uses. Nothing else is in scope; PLATFORM_ADMINISTRATOR's
--    identical 367 are NOT touched (one active user relies on them: option (b), deferred until after go-live).
-- ⚠️ Pinned: admin.fn_validate_role_interface_privilege() 81142fa13101fc8891b18f01f65cb677 (LF),
--            admin.fn_is_valid_role_interface(bigint,bigint) 0163c24e6e723c01da283cdd49c9bef3 (LF) — production's, read 2026-10-25.
--
-- ============================================================================
-- WHY (C16_DRIFT #21)
-- ============================================================================
-- These grants predate the rule that a role may hold only interfaces of its OWN application (20260930353000); most
-- likely written by the dropped auto-provision trigger (#20). The validator refuses them as new writes, but the read
-- path still honours an active grant, so each is a standing exception nobody reviewed. None is used today.
--
-- ============================================================================
-- WHAT IT DOES
-- ============================================================================
--   status = false on exactly those 369 rows. No delete, no other column, no other row, no role, no user_role.
--   Every row is recorded first in mfin.grant_status_ledger (id, role / interface / privilege with their codes, the
--   prior status and effect), so the rollback restores exactly those rows.
--   The validator lets this through: it checks only grants that are ACTIVE and ALLOW, and these become inactive.
--   An inactive grant gives no access (the read path joins rip.status = true).
--
-- LOCKING: role_interface_privilege and user_role are locked SHARE ROW EXCLUSIVE before counting, so neither a new
-- assignment onto these grants nor a change to them can slip in between the preflight and the update. Reads continue.
--
-- Schemas: admin (rows), mfin (ledger). Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
lock table admin.role_interface_privilege, admin.user_role in share row exclusive mode;

do $$
declare v_md5 text; v_admin int; v_hr int; v_wfo int; v_used int; v_roles int;
begin
  if to_regclass('mfin.grant_status_ledger') is not null then
    raise exception 'C16-5 preflight: already applied (mfin.grant_status_ledger exists). Nothing was changed.';
  end if;
  select md5(prosrc) into v_md5 from pg_proc where oid = to_regprocedure('admin.fn_validate_role_interface_privilege()');
  if v_md5 is distinct from '81142fa13101fc8891b18f01f65cb677' then
    raise exception 'C16-5 preflight (drift): admin.fn_validate_role_interface_privilege() md5 is %, expected 81142fa13101fc8891b18f01f65cb677. Nothing was changed.', coalesce(v_md5, 'missing');
  end if;
  select md5(prosrc) into v_md5 from pg_proc where oid = to_regprocedure('admin.fn_is_valid_role_interface(bigint,bigint)');
  if v_md5 is distinct from '0163c24e6e723c01da283cdd49c9bef3' then
    raise exception 'C16-5 preflight (drift): admin.fn_is_valid_role_interface(bigint,bigint) md5 is %, expected 0163c24e6e723c01da283cdd49c9bef3. Nothing was changed.', coalesce(v_md5, 'missing');
  end if;
  if not exists (select 1 from pg_trigger where tgrelid = 'admin.role_interface_privilege'::regclass
                 and tgname = 'trg_validate_role_interface_privilege' and tgenabled = 'O') then
    raise exception 'C16-5 preflight (drift): trg_validate_role_interface_privilege is missing or not enabled. Nothing was changed.';
  end if;
  select count(*) into v_roles from admin.role where role_code::text in ('ADMIN', 'HRADMIN', 'WFO_ADMIN');
  if v_roles <> 3 then
    raise exception 'C16-5 preflight (drift): expected one role each for ADMIN, HRADMIN and WFO_ADMIN, found % row(s). Nothing was changed.', v_roles;
  end if;

  -- The rows in scope: active ALLOW grants of these three roles that production's own rule refuses.
  create temporary table c16_5_target on commit drop as
    select rip.role_interface_privilege_id, rip.role_id, ro.role_code::text as role_code, rip.interface_id,
           ai.interface_code::text as interface_code, rip.privilege_id, pr.privilege_code::text as privilege_code,
           rip.status as prior_status, rip.effect::text as prior_effect
    from admin.role_interface_privilege rip
    join admin.role ro on ro.role_id = rip.role_id
    join admin.application_interface ai on ai.interface_id = rip.interface_id
    join admin.privilege pr on pr.privilege_id = rip.privilege_id
    where ro.role_code::text in ('ADMIN', 'HRADMIN', 'WFO_ADMIN')
      and rip.status and rip.effect = 'ALLOW'
      and not admin.fn_is_valid_role_interface(rip.role_id, rip.interface_id);

  select count(*) filter (where role_code = 'ADMIN'), count(*) filter (where role_code = 'HRADMIN'), count(*) filter (where role_code = 'WFO_ADMIN')
    into v_admin, v_hr, v_wfo from c16_5_target;
  if (v_admin, v_hr, v_wfo) is distinct from (367, 1, 1) then
    raise exception 'C16-5 preflight: the grants in scope changed — ADMIN %, HRADMIN %, WFO_ADMIN % (approved: 367, 1, 1). Nothing was changed.', v_admin, v_hr, v_wfo;
  end if;

  select count(*) into v_used from admin.user_role ur
  where ur.status and exists (select 1 from c16_5_target t where t.role_id = ur.role_id and t.interface_id = ur.interface_id);
  if v_used > 0 then
    raise exception 'C16-5 preflight: % active user_role row(s) use these grants; they are no longer dormant. Nothing was changed.', v_used;
  end if;

  perform set_config('c16_5.other_active_before', (select count(*)::text from admin.role_interface_privilege rip
    where rip.status and rip.role_interface_privilege_id not in (select role_interface_privilege_id from c16_5_target)), true);
end $$;

-- ============================================================================
-- PART 2 — The ledger.
-- ============================================================================
create table mfin.grant_status_ledger (
  change_code                 text        not null,
  role_interface_privilege_id bigint      not null,
  role_id                     bigint      not null,
  role_code                   text        not null,
  interface_id                bigint      not null,
  interface_code              text        not null,
  privilege_id                bigint      not null,
  privilege_code              text        not null,
  prior_status                boolean     not null,
  prior_effect                text        not null,
  new_status                  boolean     not null,
  changed_at                  timestamptz not null default now(),
  changed_by                  text        not null default current_user,
  primary key (change_code, role_interface_privilege_id)
);
comment on table mfin.grant_status_ledger is
  'Which role_interface_privilege rows a proposed file switched on or off, and their prior state, so its rollback restores exactly those (C16-5). Internal: no client access.';
alter table mfin.grant_status_ledger enable row level security;
revoke all on table mfin.grant_status_ledger from public, anon, authenticated;

insert into mfin.grant_status_ledger (change_code, role_interface_privilege_id, role_id, role_code, interface_id, interface_code,
                                      privilege_id, privilege_code, prior_status, prior_effect, new_status)
select 'C16-5', role_interface_privilege_id, role_id, role_code, interface_id, interface_code, privilege_id, privilege_code,
       prior_status, prior_effect, false
from c16_5_target;

-- ============================================================================
-- PART 3 — Switch them off.
-- ============================================================================
update admin.role_interface_privilege rip set status = false
from mfin.grant_status_ledger l
where l.change_code = 'C16-5' and l.role_interface_privilege_id = rip.role_interface_privilege_id;

-- ============================================================================
-- PART 4 — Postcheck.
-- ============================================================================
do $$
declare v_ledger int; v_off int; v_left int; v_other int;
begin
  select count(*) into v_ledger from mfin.grant_status_ledger where change_code = 'C16-5';
  select count(*) into v_off from mfin.grant_status_ledger l join admin.role_interface_privilege rip using (role_interface_privilege_id)
  where l.change_code = 'C16-5' and not rip.status;
  if v_ledger <> 369 or v_off <> 369 then
    raise exception 'C16-5 postcheck: ledger % row(s), % switched off; expected 369 and 369.', v_ledger, v_off;
  end if;
  select count(*) into v_left from admin.role_interface_privilege rip join admin.role ro on ro.role_id = rip.role_id
  where ro.role_code::text in ('ADMIN', 'HRADMIN', 'WFO_ADMIN') and rip.status and rip.effect = 'ALLOW'
    and not admin.fn_is_valid_role_interface(rip.role_id, rip.interface_id);
  if v_left <> 0 then raise exception 'C16-5 postcheck: % refused grant(s) of these roles are still active.', v_left; end if;
  select count(*) into v_other from admin.role_interface_privilege rip
  where rip.status and rip.role_interface_privilege_id not in (select role_interface_privilege_id from mfin.grant_status_ledger where change_code = 'C16-5');
  if v_other::text <> current_setting('c16_5.other_active_before') then
    raise exception 'C16-5 postcheck: other active grants changed (% before, % after).', current_setting('c16_5.other_active_before'), v_other;
  end if;
  if has_table_privilege('authenticated', 'mfin.grant_status_ledger', 'select') then
    raise exception 'C16-5 postcheck: the ledger must not be readable by authenticated.';
  end if;
  raise notice 'C16-5 applied: 369 dormant cross-application grants switched off (ADMIN 367, HRADMIN 1, WFO_ADMIN 1), recorded in mfin.grant_status_ledger. % other active grants unchanged.', v_other;
end $$;

notify pgrst, 'reload schema';

commit;
