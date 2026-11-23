-- Rollback of 76_ats_registration_PROPOSED.sql (application 11, DTSATS). PROPOSED -- NOT APPLIED.
-- Refuses (ATS76_ROLLBACK_REFUSED) when a person was given an ATS role by hand: any admin.user_role row for application 11
-- that fn_org_admin_apply did NOT create (not logged as 'user_role_added'), or any app_audit.access_change_audit row naming
-- an ATS role (its FK to admin.role has no ON DELETE action, live 2026-11-13).
-- organization_application: deletes ONLY rows logged 'ats76_org_application_added'. The owner-created rows (orgs 2, 178, 179)
-- stay. Consequence: after rollback those orgs still have app 11 with no roles or interfaces -- the state before 76.
--
-- THE LOCK (20261031110000): trg_org_admin_lock_application refuses, at COMMIT, clearing a set default_admin_role_code.
-- This reviewed rollback disables that ONE trigger around the one UPDATE and re-enables it immediately (ALTER TABLE needs
-- the table owner; the ACCESS EXCLUSIVE lock it takes on admin.application is held until this transaction COMMITs). It runs FIRST: once the code is
-- NULL, ATS_ADMIN is no longer protected, so the other deferred lock checks pass for every delete below.
-- FK order (live 2026-11-13): user_role -> interface/module/role; role_interface_privilege -> interface/role;
-- organization_role -> role; role_application -> role; application_interface -> module and parent_interface.
begin;

do $pre$
declare v_n bigint;
begin
  select count(*) into v_n from admin.user_role ur
   where ur.application_id = 11
     and not exists (select 1 from app_audit.org_admin_access_log l where l.kind = 'user_role_added'
                       and l.key = jsonb_build_object('auth_user_id', ur.auth_user_id, 'organization_id', ur.organization_id, 'role_id', ur.role_id, 'interface_id', ur.interface_id));
  if v_n > 0 then raise exception 'ATS76_ROLLBACK_REFUSED: % admin.user_role row(s) for application 11 were assigned outside the automatic org-admin grant. Nothing was changed.', v_n; end if;
  select count(*) into v_n from app_audit.access_change_audit a join admin.role r on r.role_id = a.role_id where r.application_id = 11;
  if v_n > 0 then raise exception 'ATS76_ROLLBACK_REFUSED: % app_audit.access_change_audit row(s) reference ATS roles. Nothing was changed.', v_n; end if;
  -- other FKs to admin.role with no ON DELETE action (live catalog 2026-11-13): refuse by name instead of a raw FK error
  select (select count(*) from admin.user_creation_request x join admin.role r on r.role_id = x.requested_role_id where r.application_id = 11)
       + (select count(*) from admin.user_creation_request_assignment x join admin.role r on r.role_id = x.role_id where r.application_id = 11)
       + (select count(*) from admin.organization_role_publication_backfill_log x join admin.role r on r.role_id = x.role_id where r.application_id = 11)
    into v_n;
  if v_n > 0 then raise exception 'ATS76_ROLLBACK_REFUSED: % user_creation_request / user_creation_request_assignment / organization_role_publication_backfill_log row(s) reference ATS roles. Nothing was changed.', v_n; end if;
end $pre$;

alter table admin.application disable trigger trg_org_admin_lock_application;
update admin.application set default_admin_role_code = null where application_id = 11 and default_admin_role_code = 'ATS_ADMIN';
alter table admin.application enable trigger trg_org_admin_lock_application;

create temporary table _r on commit drop as select role_id from admin.role where application_id = 11 and organization_id is null;

-- Audit/log rows are KEPT: app_audit.org_admin_access_log and app_audit.global_role_enablement_log have no FK to any row
-- deleted here (20261031100000 l.140-146, 20261009140000 l.17: plain columns, no REFERENCES), so nothing forces their deletion.
delete from admin.user_role where application_id = 11;

delete from admin.organization_application oa
 using app_audit.org_admin_access_log l
 where l.kind = 'ats76_org_application_added' and oa.organization_application_id = (l.key ->> 'organization_application_id')::uuid;

delete from admin.organization_role where role_id in (select role_id from _r);
delete from admin.role_interface_privilege where role_id in (select role_id from _r)
   or interface_id in (select interface_id from admin.application_interface where application_id = 11);
delete from admin.role_application where role_id in (select role_id from _r);
delete from admin.role where role_id in (select role_id from _r);
delete from admin.application_interface where application_id = 11 and parent_interface_id is not null;
delete from admin.application_interface where application_id = 11;
delete from admin.application_module where application_id = 11;

do $post$
begin
  if exists (select 1 from admin.role where application_id = 11) or exists (select 1 from admin.application_interface where application_id = 11)
     or exists (select 1 from admin.application_module where application_id = 11)
     or exists (select 1 from admin.application where application_id = 11 and default_admin_role_code is not null) then
    raise exception 'ATS76_ROLLBACK_POSTCHECK: application 11 registration rows remain. Rolling back.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;
