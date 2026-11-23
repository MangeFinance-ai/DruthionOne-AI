-- SUPERSEDED by 20261113224424_ats_core_schema. Do not run (20261113090100 references admin.app_user, which no longer exists; the registration file must be rewritten per ATS_NEXT_STEPS_FOR_CLAUDE_CODE.md section 2).
begin;
do $$ begin if exists(select 1 from ats.candidate limit 1) or exists(select 1 from ats.job_opening limit 1) then raise exception 'ATS_ROLLBACK_REFUSED: ATS business data exists'; end if; end $$;
drop schema ats cascade; commit; notify pgrst,'reload schema';
