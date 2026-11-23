-- Rollback of 103_ats_candidate_interviews_PROPOSED.sql. Scratch / owner-approved use only.
-- REFUSES (ATS103_ROLLBACK_BLOCKED, nothing changed) while any interview has no application (the old shape cannot hold it): cancel or link those interviews first.
-- Otherwise the four commands get their old text back, the new columns and constraints go, and application_id is NOT NULL again.
begin;

create function pg_temp.ats103_unpatch(p_sig text, p_new text, p_old text) returns void language plpgsql as $$
declare v_def text; v_n integer;
begin
  v_def := pg_get_functiondef(p_sig::regprocedure);
  v_n := (length(v_def) - length(replace(v_def, p_new, ''))) / length(p_new);
  if v_n <> 1 then raise exception 'ATS103_ROLLBACK_BLOCKED: % has % occurrence(s) of the 103 text, expected 1. Nothing was changed.', p_sig, v_n using errcode = '55000'; end if;
  execute replace(v_def, p_new, p_old);
end $$;

do $guard$
begin
  if not exists (select 1 from pg_attribute where attrelid = 'ats.interview'::regclass and attname = 'candidate_id' and not attisdropped) then
    raise exception 'ATS103_ROLLBACK_BLOCKED: 103 is not applied. Nothing was changed.' using errcode = '55000';
  end if;
  if exists (select 1 from ats.interview where application_id is null) then
    raise exception 'ATS103_ROLLBACK_BLOCKED: interviews without an application exist. Nothing was changed.' using errcode = '55000';
  end if;
end $guard$;

select pg_temp.ats103_unpatch('ats.fn_complete_interview(uuid,integer,text)',
  'if v_app_id is not null then select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update; end if;',
  'select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update;');
select pg_temp.ats103_unpatch('ats.fn_complete_interview(uuid,integer,text)', 'and application_id is not distinct from v_app_id for update;', 'and application_id = v_app_id for update;');
select pg_temp.ats103_unpatch('ats.fn_reschedule_interview(uuid,integer,timestamptz,timestamptz,text,text)',
  'if v_app_id is not null then select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update; end if;',
  'select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update;');
select pg_temp.ats103_unpatch('ats.fn_reschedule_interview(uuid,integer,timestamptz,timestamptz,text,text)', 'and application_id is not distinct from v_app_id for update;', 'and application_id = v_app_id for update;');
select pg_temp.ats103_unpatch('ats.fn_cancel_interview(uuid,integer,text)',
  'if v_app_id is not null then perform 1 from ats.candidate_application where organization_id = v_org and id = v_app_id for update; end if;',
  'perform 1 from ats.candidate_application where organization_id = v_org and id = v_app_id for update;');
select pg_temp.ats103_unpatch('ats.fn_cancel_interview(uuid,integer,text)', 'and application_id is not distinct from v_app_id for update;', 'and application_id = v_app_id for update;');
select pg_temp.ats103_unpatch('ats.fn_set_interview_panel(uuid,integer,uuid[])',
  'if v_app_id is not null then perform 1 from ats.candidate_application where organization_id = v_org and id = v_app_id for update; end if;',
  'perform 1 from ats.candidate_application where organization_id = v_org and id = v_app_id for update;');
select pg_temp.ats103_unpatch('ats.fn_set_interview_panel(uuid,integer,uuid[])', 'and application_id is not distinct from v_app_id for update;', 'and application_id = v_app_id for update;');

drop function ats.fn_schedule_candidate_interview(uuid,text,text,text,timestamptz,timestamptz,text,text,jsonb,uuid,uuid);
drop trigger interview_links on ats.interview;
drop function ats.tg_interview_links();
drop index ats.interview_candidate_idx;
alter table ats.interview drop constraint interview_submission_fk, drop constraint interview_opening_fk, drop constraint interview_candidate_fk,
  drop constraint interview_submission_needs_application_check, drop constraint interview_type_check;
alter table ats.interview drop column interview_type, drop column submission_id, drop column opening_id, drop column candidate_id;
alter table ats.interview alter column application_id set not null;
commit;
notify pgrst, 'reload schema';
