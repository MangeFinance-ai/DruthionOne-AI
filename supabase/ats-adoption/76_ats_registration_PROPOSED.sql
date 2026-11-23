-- Druthion ATS registration (application 11, DTSATS). PROPOSED -- NOT APPLIED anywhere.
-- Registers the ATS for the RBAC layer: 7 global role templates, 3 modules, 11 interfaces, the grant matrix,
-- the default administrator role, and organization_application for every active organization.
--
-- ORDER MATTERS (each step relies on triggers that exist on live, 2026-11-13 read-only catalog read):
--   a roles + role_application  -> trg_sync_global_role_enablement (20261009140000) enables each role in every org that
--                                  already has app 11 effective (live: 2, 178, 179 were provisioned before this file).
--   b modules, c interfaces     -> trg_org_admin_access_on_interface (20261031100000) fires; no protected ATS role yet, so no-op.
--   d grants                    -> trg_validate_role_interface_privilege (live) requires role.application_id = interface app.
--   e default_admin_role_code   -> trg_org_admin_access_on_application: ATS_ADMIN becomes a protected role and gets
--                                  FULL_ACCESS + every privilege FULL_ACCESS does not expand to, on all 11 (fail SOFT).
--   f organization_application  -> trg_sync_global_roles_on_org_application + trg_org_admin_access_on_org_application
--                                  (both fail-soft or silent). Provider first, then tenant roots, then descendants, because
--                                  trg_protect_organization_application_scope refuses a descendant before its root.
--   g HARD re-sync               -> fn_sync_global_role_enablement per role and fn_org_admin_apply(ATS_ADMIN), NOT the
--                                  _soft wrapper, so a failure aborts the file instead of becoming a WARNING. This is what
--                                  covers the 3 pre-existing organization_application rows whose triggers fired with no roles.
--   h POSTCHECK (named exceptions; any gap rolls everything back).
-- Rows created for organization_application are logged in app_audit.org_admin_access_log (kind 'ats76_org_application_added')
-- so the rollback removes ONLY the rows this file created; the 3 owner-created rows are left alone.
-- TAB rows (ATS_OFFER, ATS_HANDOFF) carry the owner's route and component_key (/dtsats/pipeline/offers ats.offers,
-- /dtsats/pipeline/handoff ats.handoff), is_navigable true, parent ATS_PIPELINE -- unlike WFO TABs (20261102120000: NULL, NULL, false).

begin;

do $pre$
begin
  if not exists (select 1 from admin.application where application_id = 11 and application_code = 'DTSATS' and status) then
    raise exception 'ATS76_PRECONDITION: application 11 DTSATS missing or inactive. Nothing was changed.';
  end if;
  -- Idempotent (docs/DATABASE.md §2 rule 3): a re-run is a no-op. Only FOREIGN state is refused.
  if exists (select 1 from admin.application where application_id = 11 and default_admin_role_code is not null and default_admin_role_code <> 'ATS_ADMIN') then
    raise exception 'ATS76_FOREIGN_STATE: application 11 default_admin_role_code is set to another role. Nothing was changed.';
  end if;
  if exists (select 1 from admin.role where application_id = 11 and role_code not in
               ('ATS_ADMIN','ATS_RECRUITING_MANAGER','ATS_RECRUITER','ATS_ACCOUNT_MANAGER','ATS_INTERVIEWER','ATS_HANDOFF_OFFICER','ATS_VIEWER'))
     or exists (select 1 from admin.application_module where application_id = 11 and module_code not in ('ATS_RECRUITING','ATS_VENDORS','ATS_REPORTS_SETUP'))
     or exists (select 1 from admin.application_interface where application_id = 11 and interface_code not in
               ('ATS_DASHBOARD','ATS_CANDIDATE','ATS_OPENING','ATS_PIPELINE','ATS_OFFER','ATS_HANDOFF','ATS_SUBMISSION','ATS_INTERVIEW','ATS_VENDOR','ATS_REPORT','ATS_SETUP')) then
    raise exception 'ATS76_FOREIGN_STATE: application 11 has role, module or interface codes this file does not own. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_sync_global_role_enablement(bigint)') is null
     or to_regprocedure('admin.fn_org_admin_apply(bigint,bigint,bigint,bigint)') is null
     or to_regclass('app_audit.org_admin_access_log') is null then
    raise exception 'ATS76_PRECONDITION: 20261009140000 / 20261031100000 not applied. Nothing was changed.';
  end if;
  if (select count(*) from admin.privilege where status and privilege_code in ('CREATE','READ','UPDATE','APPROVE','FULL_ACCESS')) <> 5 then
    raise exception 'ATS76_PRECONDITION: expected active privileges CREATE, READ, UPDATE, APPROVE, FULL_ACCESS. Nothing was changed.';
  end if;
end $pre$;

-- a. Roles. Shape mirrors WFO (live 2026-11-13): WFO_ADMIN 'Workforce Administrator' is_platform_protected true,
--    parent_role_id NULL, org_assignable true; EMPLOYEE / HRMANAGER is_platform_protected false, parent_role_id NULL.
insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status, org_assignable, is_platform_protected)
select v.code, v.name, v.descr, null, 11, true, true, v.prot
from (values
  ('ATS_ADMIN',              'ATS Administrator',      'Full administrator access to every active ATS interface. Automatically granted to an organization''s Organization Admin(s) when the ATS is provisioned to that organization.', true),
  ('ATS_RECRUITING_MANAGER', 'ATS Recruiting Manager', 'Runs recruiting: openings, candidates, pipeline, submissions, interviews, vendors; approves offers.', false),
  ('ATS_RECRUITER',          'ATS Recruiter',          'Works candidates, pipeline, submissions, interviews and offers.', false),
  ('ATS_ACCOUNT_MANAGER',    'ATS Account Manager',    'Owns client openings; reads recruiting progress.', false),
  ('ATS_INTERVIEWER',        'ATS Interviewer',        'Reads candidates and records interviews.', false),
  ('ATS_HANDOFF_OFFICER',    'ATS Handoff Officer',    'Approves the handoff of accepted offers.', false),
  ('ATS_VIEWER',             'ATS Viewer',             'Read-only view of the ATS.', false)
) v(code, name, descr, prot)
where not exists (select 1 from admin.role x where x.role_code = v.code and x.organization_id is null);

insert into admin.role_application (role_id, application_id, status)
select r.role_id, 11, true from admin.role r
where r.application_id = 11 and r.organization_id is null
  and not exists (select 1 from admin.role_application x where x.role_id = r.role_id and x.application_id = 11);

-- b. Modules.
insert into admin.application_module (application_id, module_code, module_name, status, display_order, is_navigable)
select 11, v.code, v.name, true, v.ord, true
from (values ('ATS_RECRUITING', 'Recruiting', 10), ('ATS_VENDORS', 'Vendors', 20), ('ATS_REPORTS_SETUP', 'Reports and setup', 30)) v(code, name, ord)
where not exists (select 1 from admin.application_module x where x.application_id = 11 and x.module_code = v.code);

-- c. Interfaces. PAGEs first (TABs reference ATS_PIPELINE).
insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, status, interface_type, route, component_key, is_navigable, display_order)
select 11, m.module_id, null, v.code, v.name, true, 'PAGE', v.route, v.ckey, true, v.ord
from (values
  ('ATS_DASHBOARD',  'ATS_RECRUITING',    'Dashboard',   '/dtsats',             'ats.home',        10),
  ('ATS_CANDIDATE',  'ATS_RECRUITING',    'Candidates',  '/dtsats/candidates',  'ats.candidates',  20),
  ('ATS_OPENING',    'ATS_RECRUITING',    'Openings',    '/dtsats/openings',    'ats.openings',    30),
  ('ATS_PIPELINE',   'ATS_RECRUITING',    'Pipeline',    '/dtsats/pipeline',    'ats.pipeline',    40),
  ('ATS_SUBMISSION', 'ATS_RECRUITING',    'Submissions', '/dtsats/submissions', 'ats.submissions', 50),
  ('ATS_INTERVIEW',  'ATS_RECRUITING',    'Interviews',  '/dtsats/interviews',  'ats.interviews',  60),
  ('ATS_VENDOR',     'ATS_VENDORS',       'Vendors',     '/dtsats/vendors',     'ats.vendors',     70),
  ('ATS_REPORT',     'ATS_REPORTS_SETUP', 'Reports',     '/dtsats/reports',     'ats.reports',     80),
  ('ATS_SETUP',      'ATS_REPORTS_SETUP', 'Setup',       '/dtsats/setup',       'ats.setup',       90)
) v(code, mod, name, route, ckey, ord)
join admin.application_module m on m.application_id = 11 and m.module_code = v.mod
where not exists (select 1 from admin.application_interface x where x.application_id = 11 and x.interface_code = v.code);

-- TABs: route and component_key exactly as the owner's table (controller ruling: the frontend registry has ats.offers and
-- ats.handoff), is_navigable true, parent ATS_PIPELINE. (WFO TABs use route/component_key NULL and is_navigable false.)
insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, status, interface_type, route, component_key, is_navigable, display_order)
select 11, p.module_id, p.interface_id, v.code, v.name, true, 'TAB', v.route, v.ckey, true, v.ord
from (values ('ATS_OFFER', 'Offers', '/dtsats/pipeline/offers', 'ats.offers', 41),
             ('ATS_HANDOFF', 'Handoff', '/dtsats/pipeline/handoff', 'ats.handoff', 42)) v(code, name, route, ckey, ord)
join admin.application_interface p on p.application_id = 11 and p.interface_code = 'ATS_PIPELINE'
where not exists (select 1 from admin.application_interface x where x.application_id = 11 and x.interface_code = v.code);

-- d. Grants (ALLOW only, no DELETE). ATS_ADMIN: FULL_ACCESS on all 11, as 20261007195000 did for WFO_ADMIN; step e/g adds
--    PUBLISH/DOWNLOAD/IMPORT/EXPORT exactly as fn_org_admin_apply did for WFO_ADMIN (live: FULL_ACCESS + those four).
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select * from (
select r.role_id, i.interface_id, p.privilege_id, 'ALLOW', true
from (values
  ('ATS_RECRUITING_MANAGER','ATS_DASHBOARD','R'),('ATS_RECRUITER','ATS_DASHBOARD','R'),('ATS_ACCOUNT_MANAGER','ATS_DASHBOARD','R'),
  ('ATS_INTERVIEWER','ATS_DASHBOARD','R'),('ATS_HANDOFF_OFFICER','ATS_DASHBOARD','R'),('ATS_VIEWER','ATS_DASHBOARD','R'),
  ('ATS_RECRUITING_MANAGER','ATS_CANDIDATE','CRU'),('ATS_RECRUITER','ATS_CANDIDATE','CRU'),('ATS_ACCOUNT_MANAGER','ATS_CANDIDATE','R'),
  ('ATS_INTERVIEWER','ATS_CANDIDATE','R'),('ATS_HANDOFF_OFFICER','ATS_CANDIDATE','R'),('ATS_VIEWER','ATS_CANDIDATE','R'),
  ('ATS_RECRUITING_MANAGER','ATS_OPENING','CRU'),('ATS_RECRUITER','ATS_OPENING','R'),('ATS_ACCOUNT_MANAGER','ATS_OPENING','CRU'),('ATS_VIEWER','ATS_OPENING','R'),
  ('ATS_RECRUITING_MANAGER','ATS_PIPELINE','CRU'),('ATS_RECRUITER','ATS_PIPELINE','CRU'),('ATS_ACCOUNT_MANAGER','ATS_PIPELINE','R'),
  ('ATS_HANDOFF_OFFICER','ATS_PIPELINE','R'),('ATS_VIEWER','ATS_PIPELINE','R'),
  ('ATS_RECRUITING_MANAGER','ATS_OFFER','CRUA'),('ATS_RECRUITER','ATS_OFFER','CRU'),('ATS_ACCOUNT_MANAGER','ATS_OFFER','R'),('ATS_HANDOFF_OFFICER','ATS_OFFER','R'),
  ('ATS_RECRUITING_MANAGER','ATS_HANDOFF','R'),('ATS_HANDOFF_OFFICER','ATS_HANDOFF','RA'),
  ('ATS_RECRUITING_MANAGER','ATS_SUBMISSION','CRU'),('ATS_RECRUITER','ATS_SUBMISSION','CRU'),('ATS_ACCOUNT_MANAGER','ATS_SUBMISSION','R'),
  ('ATS_RECRUITING_MANAGER','ATS_INTERVIEW','CRU'),('ATS_RECRUITER','ATS_INTERVIEW','CRU'),('ATS_ACCOUNT_MANAGER','ATS_INTERVIEW','R'),('ATS_INTERVIEWER','ATS_INTERVIEW','RU'),
  ('ATS_RECRUITING_MANAGER','ATS_VENDOR','CRU'),('ATS_RECRUITER','ATS_VENDOR','R'),('ATS_ACCOUNT_MANAGER','ATS_VENDOR','R'),
  ('ATS_RECRUITING_MANAGER','ATS_REPORT','R'),('ATS_RECRUITER','ATS_REPORT','R'),('ATS_ACCOUNT_MANAGER','ATS_REPORT','R'),('ATS_VIEWER','ATS_REPORT','R')
) g(role_code, iface, letters)
cross join lateral (select unnest(string_to_array(g.letters, null)) as l) x
join admin.role r on r.role_code = g.role_code and r.organization_id is null and r.application_id = 11
join admin.application_interface i on i.application_id = 11 and i.interface_code = g.iface
join admin.privilege p on p.privilege_code = case x.l when 'C' then 'CREATE' when 'R' then 'READ' when 'U' then 'UPDATE' when 'A' then 'APPROVE' end
union all
select r.role_id, i.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface i on i.application_id = 11
join admin.privilege p on p.privilege_code = 'FULL_ACCESS'
where r.role_code = 'ATS_ADMIN' and r.organization_id is null and r.application_id = 11
) w(role_id, interface_id, privilege_id, effect, status)
where not exists (select 1 from admin.role_interface_privilege x where x.role_id = w.role_id and x.interface_id = w.interface_id and x.privilege_id = w.privilege_id);

-- e. Default administrator role (first set is allowed by trg_org_admin_lock_application). Guarded with "is null", not
--    "is distinct from 'ATS_ADMIN'": a foreign value was already refused above, so the two are equivalent here, and "is null"
--    states the only transition this file may make (NULL -> ATS_ADMIN); a re-run updates nothing and fires no trigger.
update admin.application set default_admin_role_code = 'ATS_ADMIN' where application_id = 11 and default_admin_role_code is null;

-- f. organization_application for every active organization: provider (0), tenant roots (1), descendants (2).
do $orgapp$
declare r record; v_id uuid; v_provider bigint := admin.fn_provider_organization_id();
begin
  for r in
    select o.organization_id,
           case when o.organization_id = v_provider then 0
                when admin.fn_tenant_root_organization_id(o.organization_id) = o.organization_id then 1
                else 2 end as tier
    from admin.organization o
    where o.status
      and not exists (select 1 from admin.organization_application x where x.organization_id = o.organization_id and x.application_id = 11)
    order by 2, 1
  loop
    insert into admin.organization_application (organization_id, application_id, status, is_default)
    values (r.organization_id, 11, true, false)
    returning organization_application_id into v_id;
    insert into app_audit.org_admin_access_log (kind, key, prev)
    values ('ats76_org_application_added', jsonb_build_object('organization_application_id', v_id, 'organization_id', r.organization_id), null);
  end loop;
end $orgapp$;

-- g. Hard re-sync: covers the 3 pre-existing rows and any soft trigger that only WARNED.
do $resync$
declare r record; v jsonb;
begin
  for r in select role_id from admin.role where application_id = 11 and organization_id is null order by role_id loop
    perform admin.fn_sync_global_role_enablement(r.role_id);
  end loop;
  v := admin.fn_org_admin_apply((select role_id from admin.role where role_code = 'ATS_ADMIN' and organization_id is null));
  raise notice 'ATS76 fn_org_admin_apply(ATS_ADMIN): %', v;
end $resync$;

-- h. POSTCHECK.
do $post$
declare v_n bigint;
begin
  if (select count(*) from admin.application_interface where application_id = 11 and status) <> 11 then
    raise exception 'ATS76_POSTCHECK: expected 11 active interfaces. Rolling back.'; end if;
  if (select count(*) from admin.role where application_id = 11 and organization_id is null and status and org_assignable) <> 7 then
    raise exception 'ATS76_POSTCHECK: expected 7 global roles. Rolling back.'; end if;
  select count(*) into v_n from admin.organization o where o.status
    and not exists (select 1 from admin.organization_application x where x.organization_id = o.organization_id and x.application_id = 11 and x.status);
  if v_n > 0 then raise exception 'ATS76_POSTCHECK: % active organization(s) without application 11. Rolling back.', v_n; end if;
  select count(*) into v_n from admin.organization o join admin.role r on r.application_id = 11 and r.organization_id is null
    where o.status and not exists (select 1 from admin.organization_role x where x.organization_id = o.organization_id and x.role_id = r.role_id and x.status);
  if v_n > 0 then raise exception 'ATS76_POSTCHECK: % (organization, role) pair(s) not enabled. Rolling back.', v_n; end if;
  select count(*) into v_n from admin.fn_org_admin_target_grants((select role_id from admin.role where role_code = 'ATS_ADMIN' and organization_id is null)) t
    where not exists (select 1 from admin.role_interface_privilege x where x.role_id = t.role_id and x.interface_id = t.interface_id and x.privilege_id = t.privilege_id and x.effect = 'ALLOW' and x.status);
  if v_n > 0 then raise exception 'ATS76_POSTCHECK: % ATS_ADMIN grant row(s) missing. Rolling back.', v_n; end if;
  select count(*) into v_n from admin.fn_org_admin_active_admins() a
    join admin.application_interface ai on ai.application_id = 11 and ai.status
    -- same predicate file 24's postcheck applies (an assignment the validator refuses is not a gap)
    where admin.fn_is_valid_user_role_assignment(a.auth_user_id, (select role_id from admin.role where role_code = 'ATS_ADMIN' and organization_id is null), a.organization_id, 11, ai.module_id, ai.interface_id)
      and not exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ATS_ADMIN' and r.organization_id is null
                      where ur.auth_user_id = a.auth_user_id and ur.organization_id = a.organization_id and ur.interface_id = ai.interface_id and ur.status);
  if v_n > 0 then raise exception 'ATS76_POSTCHECK: % org-admin x ATS interface row(s) missing ATS_ADMIN. Rolling back.', v_n; end if;
end $post$;

notify pgrst, 'reload schema';
commit;
