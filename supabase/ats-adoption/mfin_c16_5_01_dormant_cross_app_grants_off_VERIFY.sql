-- Read-only verify for mfin_c16_5_01_dormant_cross_app_grants_off_PROPOSED.sql. Selects only.
-- Queries 1, 3 and 4 read the ledger, so they need C16-5 applied. Query 2 is useful BEFORE applying too: it shows exactly what the preflight counts (expect ADMIN 367, HRADMIN 1,
-- WFO_ADMIN 1, all with 0 active assignments; PLATFORM_ADMINISTRATOR 367 with 1 — out of scope).

-- 1. The ledger, per role (after applying: ADMIN 367, HRADMIN 1, WFO_ADMIN 1; now_off = recorded).
select l.role_code, count(*) as recorded, count(*) filter (where not rip.status) as now_off,
       count(*) filter (where rip.role_interface_privilege_id is null) as missing, min(l.changed_at) as changed_at, min(l.changed_by) as changed_by
from mfin.grant_status_ledger l left join admin.role_interface_privilege rip using (role_interface_privilege_id)
where l.change_code = 'C16-5'
group by l.role_code order by 1;

-- 2. Active ALLOW grants production's rule refuses, per role, and the active assignments using them
--    (after applying: only PLATFORM_ADMINISTRATOR, 367, used by 1).
select ro.role_code::text as role_code, count(*) as refused_active_grants, count(distinct rip.interface_id) as interfaces,
       (select count(*) from admin.user_role ur where ur.status and ur.role_id = ro.role_id
          and ur.interface_id in (select r2.interface_id from admin.role_interface_privilege r2 where r2.role_id = ro.role_id and r2.status
                                  and r2.effect = 'ALLOW' and not admin.fn_is_valid_role_interface(r2.role_id, r2.interface_id))) as active_assignments
from admin.role_interface_privilege rip join admin.role ro on ro.role_id = rip.role_id
where rip.status and rip.effect = 'ALLOW' and not admin.fn_is_valid_role_interface(rip.role_id, rip.interface_id)
group by ro.role_id, ro.role_code order by 1;

-- 3. The validator: pinned bodies, trigger enabled (tgenabled 'O'), ledger closed to clients.
select (select md5(prosrc) from pg_proc where oid = to_regprocedure('admin.fn_validate_role_interface_privilege()')) as validator_md5,
       (select md5(prosrc) from pg_proc where oid = to_regprocedure('admin.fn_is_valid_role_interface(bigint,bigint)')) as rule_md5,
       (select tgenabled from pg_trigger where tgrelid = 'admin.role_interface_privilege'::regclass and tgname = 'trg_validate_role_interface_privilege') as trigger_enabled,
       has_table_privilege('authenticated', 'mfin.grant_status_ledger', 'select') as ledger_readable_by_authenticated;

-- 4. Each switched-off grant (one row per grant).
select l.role_code, l.interface_code, l.privilege_code, l.role_interface_privilege_id, rip.status as active_now
from mfin.grant_status_ledger l left join admin.role_interface_privilege rip using (role_interface_privilege_id)
where l.change_code = 'C16-5' order by 1, 2, 3;
