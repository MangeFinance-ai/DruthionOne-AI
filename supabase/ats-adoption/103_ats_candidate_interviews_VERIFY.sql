-- Static pins for 103_ats_candidate_interviews_PROPOSED.sql. Read-only. Prints '103 verify OK'.
do $$
declare f text;
begin
  if (select is_nullable from information_schema.columns where table_schema = 'ats' and table_name = 'interview' and column_name = 'application_id') <> 'YES' then raise exception 'FAIL: application_id is NOT NULL'; end if;
  if (select is_nullable from information_schema.columns where table_schema = 'ats' and table_name = 'interview' and column_name = 'candidate_id') <> 'NO' then raise exception 'FAIL: candidate_id must be NOT NULL'; end if;
  if exists (select 1 from ats.interview where candidate_id is null) then raise exception 'FAIL: an interview has no candidate'; end if;
  foreach f in array array['interview_candidate_fk','interview_opening_fk','interview_submission_fk','interview_type_check','interview_submission_needs_application_check'] loop
    if not exists (select 1 from pg_constraint where conrelid = 'ats.interview'::regclass and conname = f) then raise exception 'FAIL: constraint % missing', f; end if;
  end loop;
  if has_table_privilege('authenticated', 'ats.interview', 'insert') or has_table_privilege('authenticated', 'ats.interview', 'update') or has_table_privilege('authenticated', 'ats.interview', 'delete') then raise exception 'FAIL: a client can write interviews directly'; end if;
  if has_function_privilege('anon', 'ats.fn_schedule_candidate_interview(uuid,text,text,text,timestamptz,timestamptz,text,text,jsonb,uuid,uuid)', 'execute')
     or not has_function_privilege('authenticated', 'ats.fn_schedule_candidate_interview(uuid,text,text,text,timestamptz,timestamptz,text,text,jsonb,uuid,uuid)', 'execute') then raise exception 'FAIL: fn_schedule_candidate_interview ACL'; end if;
  if has_function_privilege('authenticated', 'ats.tg_interview_links()', 'execute') then raise exception 'FAIL: trigger function executable by clients'; end if;
  foreach f in array array['ats.fn_complete_interview(uuid,integer,text)','ats.fn_cancel_interview(uuid,integer,text)','ats.fn_set_interview_panel(uuid,integer,uuid[])','ats.fn_reschedule_interview(uuid,integer,timestamptz,timestamptz,text,text)'] loop
    if pg_get_functiondef(f::regprocedure) !~ 'application_id is not distinct from v_app_id' then raise exception 'FAIL: % cannot lock an interview with no application', f; end if;
  end loop;
end $$;
select '103 verify OK';
