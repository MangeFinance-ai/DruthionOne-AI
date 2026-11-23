begin;

create or replace function wfo.fn_ats_stamp_updated_at()
returns trigger
language plpgsql
set search_path = pg_catalog
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

create or replace function wfo.fn_ats_validate_record()
returns trigger
language plpgsql
set search_path = pg_catalog
as $$
declare
  v_allowed text[];
begin
  if tg_table_name = 'wfo_ats_opening' then
    v_allowed := array['DRAFT','PENDING_APPROVAL','OPEN','ON_HOLD','CLOSED','CANCELLED'];
  elsif tg_table_name = 'wfo_ats_candidate' then
    v_allowed := array['ACTIVE','ARCHIVED'];
  elsif tg_table_name = 'wfo_ats_application' then
    v_allowed := array['ACTIVE','HIRED','REJECTED','WITHDRAWN'];
  elsif tg_table_name = 'wfo_ats_interview' then
    v_allowed := array['SCHEDULED','COMPLETED','CANCELLED','NO_SHOW'];
  elsif tg_table_name = 'wfo_ats_scorecard' then
    v_allowed := array['DRAFT','SUBMITTED'];
  elsif tg_table_name = 'wfo_ats_offer' then
    v_allowed := array['DRAFT','PENDING_APPROVAL','APPROVED','SENT','ACCEPTED','DECLINED','WITHDRAWN','REJECTED'];
  else
    return new;
  end if;
  if not (new.status = any(v_allowed)) then
    raise exception using errcode = '23514', message = 'Invalid Talent Acquisition status.';
  end if;
  return new;
end;
$$;

create table wfo.wfo_ats_opening (
  opening_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  requisition_code text not null,
  title text not null,
  department_id uuid references wfo.wfo_department(department_id),
  job_id uuid references wfo.wfo_job(job_id),
  hiring_manager_employee_id uuid references wfo.wfo_employee(employee_id),
  recruiter_employee_id uuid references wfo.wfo_employee(employee_id),
  positions integer not null default 1,
  location text,
  employment_type text not null default 'employee',
  description text,
  target_date date,
  status text not null default 'DRAFT',
  approved_at timestamptz,
  approved_by uuid,
  decision_note text,
  created_by uuid default auth.uid(),
  updated_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
grant select, insert, update, delete on wfo.wfo_ats_opening to authenticated;
grant all on wfo.wfo_ats_opening to service_role;
alter table wfo.wfo_ats_opening enable row level security;
create unique index wfo_ats_opening_org_code_uq on wfo.wfo_ats_opening (organization_id, lower(requisition_code));
create index wfo_ats_opening_org_status_idx on wfo.wfo_ats_opening (organization_id, status, target_date);

create table wfo.wfo_ats_candidate (
  candidate_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  first_name text not null,
  last_name text not null,
  preferred_name text,
  email text not null,
  phone text,
  city text,
  country_code text,
  source text,
  resume_storage_path text,
  consent_at timestamptz,
  status text not null default 'ACTIVE',
  created_by uuid default auth.uid(),
  updated_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
grant select, insert, update, delete on wfo.wfo_ats_candidate to authenticated;
grant all on wfo.wfo_ats_candidate to service_role;
alter table wfo.wfo_ats_candidate enable row level security;
create unique index wfo_ats_candidate_org_email_uq on wfo.wfo_ats_candidate (organization_id, lower(email));
create index wfo_ats_candidate_org_name_idx on wfo.wfo_ats_candidate (organization_id, lower(last_name), lower(first_name));

create table wfo.wfo_ats_application (
  application_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  opening_id uuid not null references wfo.wfo_ats_opening(opening_id),
  candidate_id uuid not null references wfo.wfo_ats_candidate(candidate_id),
  current_stage text not null default 'NEW',
  status text not null default 'ACTIVE',
  rating numeric(3,2),
  source text,
  owner_employee_id uuid references wfo.wfo_employee(employee_id),
  applied_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (organization_id, opening_id, candidate_id)
);
grant select, insert, update, delete on wfo.wfo_ats_application to authenticated;
grant all on wfo.wfo_ats_application to service_role;
alter table wfo.wfo_ats_application enable row level security;
create index wfo_ats_application_pipeline_idx on wfo.wfo_ats_application (organization_id, opening_id, current_stage, status);

create table wfo.wfo_ats_stage_history (
  stage_history_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  application_id uuid not null references wfo.wfo_ats_application(application_id),
  from_stage text,
  to_stage text not null,
  reason text,
  changed_by uuid default auth.uid(),
  changed_at timestamptz not null default now()
);
grant select, insert on wfo.wfo_ats_stage_history to authenticated;
grant all on wfo.wfo_ats_stage_history to service_role;
alter table wfo.wfo_ats_stage_history enable row level security;
create index wfo_ats_stage_history_app_idx on wfo.wfo_ats_stage_history (organization_id, application_id, changed_at desc);

create table wfo.wfo_ats_interview (
  interview_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  application_id uuid not null references wfo.wfo_ats_application(application_id),
  interview_type text not null default 'INTERVIEW',
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  timezone text not null default 'UTC',
  mode text not null default 'VIDEO',
  location_or_link text,
  interviewer_employee_ids uuid[] not null default '{}',
  status text not null default 'SCHEDULED',
  notes text,
  created_by uuid default auth.uid(),
  updated_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
grant select, insert, update, delete on wfo.wfo_ats_interview to authenticated;
grant all on wfo.wfo_ats_interview to service_role;
alter table wfo.wfo_ats_interview enable row level security;
create index wfo_ats_interview_schedule_idx on wfo.wfo_ats_interview (organization_id, starts_at, status);

create table wfo.wfo_ats_scorecard (
  scorecard_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  interview_id uuid not null references wfo.wfo_ats_interview(interview_id),
  interviewer_employee_id uuid not null references wfo.wfo_employee(employee_id),
  recommendation text,
  rating numeric(3,2),
  strengths text,
  concerns text,
  notes text,
  status text not null default 'DRAFT',
  submitted_at timestamptz,
  created_by uuid default auth.uid(),
  updated_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (organization_id, interview_id, interviewer_employee_id)
);
grant select, insert, update on wfo.wfo_ats_scorecard to authenticated;
grant all on wfo.wfo_ats_scorecard to service_role;
alter table wfo.wfo_ats_scorecard enable row level security;

create table wfo.wfo_ats_offer (
  offer_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  application_id uuid not null references wfo.wfo_ats_application(application_id),
  currency_code text not null,
  base_salary numeric(18,2) not null,
  bonus_amount numeric(18,2),
  equity_summary text,
  start_date date,
  expires_at timestamptz,
  document_storage_path text,
  status text not null default 'DRAFT',
  approved_at timestamptz,
  approved_by uuid,
  decision_note text,
  created_by uuid default auth.uid(),
  updated_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (organization_id, application_id)
);
grant select, insert, delete on wfo.wfo_ats_offer to authenticated;
grant update (currency_code, base_salary, bonus_amount, equity_summary, start_date, expires_at, document_storage_path, updated_by, updated_at) on wfo.wfo_ats_offer to authenticated;
grant all on wfo.wfo_ats_offer to service_role;
alter table wfo.wfo_ats_offer enable row level security;
create index wfo_ats_offer_status_idx on wfo.wfo_ats_offer (organization_id, status, expires_at);

create or replace function wfo.fn_ats_enforce_organization()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, wfo
as $$
declare v_parent_org bigint;
begin
  if tg_table_name = 'wfo_ats_application' then
    select organization_id into v_parent_org from wfo.wfo_ats_opening where opening_id = new.opening_id;
    if v_parent_org is distinct from new.organization_id or not exists (select 1 from wfo.wfo_ats_candidate c where c.candidate_id=new.candidate_id and c.organization_id=new.organization_id) then raise exception using errcode='23514', message='Talent application references must belong to the active organization.'; end if;
  elsif tg_table_name = 'wfo_ats_stage_history' then
    select organization_id into v_parent_org from wfo.wfo_ats_application where application_id=new.application_id;
    if v_parent_org is distinct from new.organization_id then raise exception using errcode='23514', message='Stage history must belong to the application organization.'; end if;
  elsif tg_table_name = 'wfo_ats_interview' then
    select organization_id into v_parent_org from wfo.wfo_ats_application where application_id=new.application_id;
    if v_parent_org is distinct from new.organization_id or new.ends_at <= new.starts_at then raise exception using errcode='23514', message='Interview organization and schedule are invalid.'; end if;
  elsif tg_table_name = 'wfo_ats_scorecard' then
    select organization_id into v_parent_org from wfo.wfo_ats_interview where interview_id=new.interview_id;
    if v_parent_org is distinct from new.organization_id then raise exception using errcode='23514', message='Scorecard must belong to the interview organization.'; end if;
  elsif tg_table_name = 'wfo_ats_offer' then
    select organization_id into v_parent_org from wfo.wfo_ats_application where application_id=new.application_id;
    if v_parent_org is distinct from new.organization_id or new.base_salary < 0 or coalesce(new.bonus_amount,0) < 0 then raise exception using errcode='23514', message='Offer organization and compensation are invalid.'; end if;
  elsif tg_table_name = 'wfo_ats_opening' then
    if new.positions < 1 then raise exception using errcode='23514', message='An opening must contain at least one position.'; end if;
  end if;
  return new;
end;
$$;

create or replace function wfo.fn_ats_record_stage_change()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, wfo
as $$
begin
  if new.current_stage is distinct from old.current_stage then
    insert into wfo.wfo_ats_stage_history (organization_id, application_id, from_stage, to_stage, changed_by)
    values (new.organization_id, new.application_id, old.current_stage, new.current_stage, auth.uid());
  end if;
  return new;
end;
$$;

create or replace function wfo.fn_ats_decide_offer(p_offer_id uuid, p_decision text, p_reason text default null)
returns wfo.wfo_ats_offer
language plpgsql
security definer
set search_path = pg_catalog, wfo, admin
as $$
declare v_offer wfo.wfo_ats_offer;
begin
  select * into v_offer from wfo.wfo_ats_offer where offer_id=p_offer_id and organization_id=admin.fn_caller_organization_id() for update;
  if not found then raise exception using errcode='P0002', message='Offer not found in the active organization.'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_offer.organization_id, array['WFO_ATS_OFFER'], 'APPROVE') then raise exception using errcode='42501', message='You do not have permission to approve or reject offers.'; end if;
  if p_decision not in ('APPROVED','REJECTED') then raise exception using errcode='22023', message='Decision must be APPROVED or REJECTED.'; end if;
  if p_decision='REJECTED' and nullif(btrim(p_reason),'') is null then raise exception using errcode='23514', message='A reason is required when rejecting an offer.'; end if;
  update wfo.wfo_ats_offer set status=p_decision, approved_at=case when p_decision='APPROVED' then now() else null end, approved_by=auth.uid(), decision_note=nullif(btrim(p_reason),''), updated_by=auth.uid(), updated_at=now() where offer_id=p_offer_id returning * into v_offer;
  return v_offer;
end;
$$;
revoke all on function wfo.fn_ats_decide_offer(uuid,text,text) from public, anon;
grant execute on function wfo.fn_ats_decide_offer(uuid,text,text) to authenticated, service_role;

create trigger wfo_ats_opening_updated before update on wfo.wfo_ats_opening for each row execute function wfo.fn_ats_stamp_updated_at();
create trigger wfo_ats_candidate_updated before update on wfo.wfo_ats_candidate for each row execute function wfo.fn_ats_stamp_updated_at();
create trigger wfo_ats_application_updated before update on wfo.wfo_ats_application for each row execute function wfo.fn_ats_stamp_updated_at();
create trigger wfo_ats_interview_updated before update on wfo.wfo_ats_interview for each row execute function wfo.fn_ats_stamp_updated_at();
create trigger wfo_ats_scorecard_updated before update on wfo.wfo_ats_scorecard for each row execute function wfo.fn_ats_stamp_updated_at();
create trigger wfo_ats_offer_updated before update on wfo.wfo_ats_offer for each row execute function wfo.fn_ats_stamp_updated_at();
create trigger wfo_ats_opening_validate before insert or update on wfo.wfo_ats_opening for each row execute function wfo.fn_ats_validate_record();
create trigger wfo_ats_candidate_validate before insert or update on wfo.wfo_ats_candidate for each row execute function wfo.fn_ats_validate_record();
create trigger wfo_ats_application_validate before insert or update on wfo.wfo_ats_application for each row execute function wfo.fn_ats_validate_record();
create trigger wfo_ats_interview_validate before insert or update on wfo.wfo_ats_interview for each row execute function wfo.fn_ats_validate_record();
create trigger wfo_ats_scorecard_validate before insert or update on wfo.wfo_ats_scorecard for each row execute function wfo.fn_ats_validate_record();
create trigger wfo_ats_offer_validate before insert or update on wfo.wfo_ats_offer for each row execute function wfo.fn_ats_validate_record();
create trigger wfo_ats_application_org before insert or update on wfo.wfo_ats_application for each row execute function wfo.fn_ats_enforce_organization();
create trigger wfo_ats_stage_history_org before insert or update on wfo.wfo_ats_stage_history for each row execute function wfo.fn_ats_enforce_organization();
create trigger wfo_ats_interview_org before insert or update on wfo.wfo_ats_interview for each row execute function wfo.fn_ats_enforce_organization();
create trigger wfo_ats_scorecard_org before insert or update on wfo.wfo_ats_scorecard for each row execute function wfo.fn_ats_enforce_organization();
create trigger wfo_ats_offer_org before insert or update on wfo.wfo_ats_offer for each row execute function wfo.fn_ats_enforce_organization();
create trigger wfo_ats_opening_org before insert or update on wfo.wfo_ats_opening for each row execute function wfo.fn_ats_enforce_organization();
create trigger wfo_ats_application_stage after update of current_stage on wfo.wfo_ats_application for each row execute function wfo.fn_ats_record_stage_change();

create policy must_change_password_guard on wfo.wfo_ats_opening as restrictive for all to authenticated using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy active_organization_only on wfo.wfo_ats_opening as restrictive for all to authenticated using (organization_id=(select admin.fn_caller_organization_id())) with check (organization_id=(select admin.fn_caller_organization_id()));
create policy ats_opening_read on wfo.wfo_ats_opening for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_OPENING'],'READ'));
create policy ats_opening_create on wfo.wfo_ats_opening for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_OPENING'],'CREATE'));
create policy ats_opening_update on wfo.wfo_ats_opening for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_OPENING'],'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_OPENING'],'UPDATE'));
create policy ats_opening_delete on wfo.wfo_ats_opening for delete to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_OPENING'],'DELETE'));

create policy must_change_password_guard on wfo.wfo_ats_candidate as restrictive for all to authenticated using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy active_organization_only on wfo.wfo_ats_candidate as restrictive for all to authenticated using (organization_id=(select admin.fn_caller_organization_id())) with check (organization_id=(select admin.fn_caller_organization_id()));
create policy ats_candidate_read on wfo.wfo_ats_candidate for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_CANDIDATE','WFO_ATS_PIPELINE','WFO_ATS_INTERVIEW','WFO_ATS_OFFER'],'READ'));
create policy ats_candidate_create on wfo.wfo_ats_candidate for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_CANDIDATE'],'CREATE'));
create policy ats_candidate_update on wfo.wfo_ats_candidate for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_CANDIDATE'],'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_CANDIDATE'],'UPDATE'));
create policy ats_candidate_delete on wfo.wfo_ats_candidate for delete to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_CANDIDATE'],'DELETE'));

create policy must_change_password_guard on wfo.wfo_ats_application as restrictive for all to authenticated using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy active_organization_only on wfo.wfo_ats_application as restrictive for all to authenticated using (organization_id=(select admin.fn_caller_organization_id())) with check (organization_id=(select admin.fn_caller_organization_id()));
create policy ats_application_read on wfo.wfo_ats_application for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_CANDIDATE','WFO_ATS_PIPELINE','WFO_ATS_INTERVIEW','WFO_ATS_OFFER'],'READ'));
create policy ats_application_create on wfo.wfo_ats_application for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_CANDIDATE','WFO_ATS_PIPELINE'],'CREATE'));
create policy ats_application_update on wfo.wfo_ats_application for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_CANDIDATE','WFO_ATS_PIPELINE'],'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_CANDIDATE','WFO_ATS_PIPELINE'],'UPDATE'));
create policy ats_application_delete on wfo.wfo_ats_application for delete to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_CANDIDATE'],'DELETE'));

create policy must_change_password_guard on wfo.wfo_ats_stage_history as restrictive for all to authenticated using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy active_organization_only on wfo.wfo_ats_stage_history as restrictive for all to authenticated using (organization_id=(select admin.fn_caller_organization_id())) with check (organization_id=(select admin.fn_caller_organization_id()));
create policy ats_stage_history_read on wfo.wfo_ats_stage_history for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_PIPELINE','WFO_ATS_CANDIDATE'],'READ'));
create policy ats_stage_history_create on wfo.wfo_ats_stage_history for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_PIPELINE'],'UPDATE'));

create policy must_change_password_guard on wfo.wfo_ats_interview as restrictive for all to authenticated using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy active_organization_only on wfo.wfo_ats_interview as restrictive for all to authenticated using (organization_id=(select admin.fn_caller_organization_id())) with check (organization_id=(select admin.fn_caller_organization_id()));
create policy ats_interview_read on wfo.wfo_ats_interview for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_INTERVIEW'],'READ'));
create policy ats_interview_create on wfo.wfo_ats_interview for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_INTERVIEW'],'CREATE'));
create policy ats_interview_update on wfo.wfo_ats_interview for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_INTERVIEW'],'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_INTERVIEW'],'UPDATE'));
create policy ats_interview_delete on wfo.wfo_ats_interview for delete to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_INTERVIEW'],'DELETE'));

create policy must_change_password_guard on wfo.wfo_ats_scorecard as restrictive for all to authenticated using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy active_organization_only on wfo.wfo_ats_scorecard as restrictive for all to authenticated using (organization_id=(select admin.fn_caller_organization_id())) with check (organization_id=(select admin.fn_caller_organization_id()));
create policy ats_scorecard_read on wfo.wfo_ats_scorecard for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_INTERVIEW'],'READ'));
create policy ats_scorecard_create on wfo.wfo_ats_scorecard for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_INTERVIEW'],'CREATE'));
create policy ats_scorecard_update on wfo.wfo_ats_scorecard for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_INTERVIEW'],'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_INTERVIEW'],'UPDATE'));

create policy must_change_password_guard on wfo.wfo_ats_offer as restrictive for all to authenticated using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy active_organization_only on wfo.wfo_ats_offer as restrictive for all to authenticated using (organization_id=(select admin.fn_caller_organization_id())) with check (organization_id=(select admin.fn_caller_organization_id()));
create policy ats_offer_read on wfo.wfo_ats_offer for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_OFFER'],'READ'));
create policy ats_offer_create on wfo.wfo_ats_offer for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_OFFER'],'CREATE'));
create policy ats_offer_update on wfo.wfo_ats_offer for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_OFFER'],'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_OFFER'],'UPDATE'));
create policy ats_offer_delete on wfo.wfo_ats_offer for delete to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id,array['WFO_ATS_OFFER'],'DELETE'));

commit;