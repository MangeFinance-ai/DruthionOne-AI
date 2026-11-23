-- SUPERSEDED by 20261113224424_ats_core_schema. Do not run (20261113090100 references admin.app_user, which no longer exists; the registration file must be rewritten per ATS_NEXT_STEPS_FOR_CLAUDE_CODE.md section 2).
-- PROPOSED / UNAPPLIED. Review against the live catalogue before execution.
begin;
do $$ begin
  if to_regclass('admin.application') is null or to_regclass('admin.application_module') is null or to_regclass('admin.application_interface') is null then
    raise exception 'ATS_PREFLIGHT: required Druthion admin registry tables are missing';
  end if;
  if (select count(*) from admin.application where application_code='ATS') > 1 then raise exception 'ATS_PREFLIGHT: ambiguous ATS application identity'; end if;
end $$;

insert into admin.application(parent_application_id,application_code,application_name,application_description,route,display_order,is_navigable,status)
select null,'ATS','Druthion ATS','Consulting recruitment and candidate operations.','/ats',35,true,true
where not exists(select 1 from admin.application where application_code='ATS');

with wanted(code,name,description,display_order) as (values
 ('ATS_HOME','Home','Permission-scoped ATS work queues.',10),
 ('ATS_RECRUITING','Recruiting','Openings, candidates and pipeline.',20),
 ('ATS_DECISIONS','Decisions','Interviews, offers and authorized handoff.',30),
 ('ATS_PORTALS','Portals','Phase 2 portal placeholders.',90)
)
insert into admin.application_module(application_id,module_code,module_name,module_description,parent_module_id,route,display_order,is_navigable,status)
select a.application_id,w.code,w.name,w.description,null,null,w.display_order,true,true from wanted w join admin.application a on a.application_code='ATS'
where not exists(select 1 from admin.application_module m where m.application_id=a.application_id and m.module_code=w.code);

with wanted(module_code,code,name,description,route,component_key,display_order,navigable) as (values
 ('ATS_HOME','ATS_DASHBOARD','Home','ATS daily dispatch.','/ats/dashboard','ats.dashboard',10,true),
 ('ATS_RECRUITING','ATS_OPENING','Job Openings','Consulting requisitions.','/ats/openings','ats.openings',10,true),
 ('ATS_RECRUITING','ATS_CANDIDATE','Candidates','Organization-scoped candidate records.','/ats/candidates','ats.candidates',20,true),
 ('ATS_RECRUITING','ATS_PIPELINE','Pipeline','Governed candidate stage workflow.','/ats/pipeline','ats.pipeline',30,true),
 ('ATS_RECRUITING','ATS_SUBMISSION','Submissions','Client package delivery and response tracking.','/ats/submissions','ats.submissions',40,true),
 ('ATS_DECISIONS','ATS_INTERVIEW','Interviews','Interview scheduling and feedback.','/ats/interviews','ats.interviews',10,true),
 ('ATS_DECISIONS','ATS_OFFER','Offers','Offer versions, approvals and acceptance.','/ats/offers','ats.offers',20,true),
 ('ATS_DECISIONS','ATS_VENDOR','Vendors','Vendor protocols, placements, invoices and compliance.','/ats/vendors','ats.vendors',25,true),
 ('ATS_DECISIONS','ATS_HANDOFF','WFO Handoff','Authorized candidate-to-employee handoff.',null,'ats.handoff',30,false),
 ('ATS_HOME','ATS_REPORT','Reports','ATS conversion, velocity and SLA reporting.','/ats/reports','ats.reports',20,true),
 ('ATS_HOME','ATS_SETUP','Guided Setup','Organization ATS configuration.','/ats/setup','ats.setup',30,true),
 ('ATS_PORTALS','ATS_CANDIDATE_PORTAL','Candidate Portal','Phase 2 scaffold.','/ats/portals/candidate','ats.portal.candidate',10,true),
 ('ATS_PORTALS','ATS_VENDOR_PORTAL','Vendor Portal','Phase 2 scaffold.','/ats/portals/vendor','ats.portal.vendor',20,true)
)
insert into admin.application_interface(application_id,module_id,parent_interface_id,interface_code,interface_name,interface_description,interface_type,route,component_key,is_navigable,display_order,status)
select a.application_id,m.module_id,null,w.code,w.name,w.description,'PAGE',w.route,w.component_key,w.navigable,w.display_order,true
from wanted w join admin.application a on a.application_code='ATS' join admin.application_module m on m.application_id=a.application_id and m.module_code=w.module_code
where not exists(select 1 from admin.application_interface i where i.application_id=a.application_id and i.module_id=m.module_id and i.interface_code=w.code);

-- Preserve canonical WFO rows and links; remove only their navigation visibility.
update admin.application_interface set is_navigable=false,updated_at=now()
where application_id=(select application_id from admin.application where application_code='WFO')
and interface_code in ('WFO_ATS_OPENING','WFO_ATS_CANDIDATE','WFO_ATS_PIPELINE','WFO_ATS_INTERVIEW','WFO_ATS_OFFER');

-- No tenant entitlement or non-admin role grants are auto-created. Administrators use the existing
-- organization_application and role_interface_privilege workflows after review.
commit;
notify pgrst,'reload schema';
