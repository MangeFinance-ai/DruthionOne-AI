-- SUPERSEDED by 20261113224424_ats_core_schema. Do not run (20261113090100 references admin.app_user, which no longer exists; the registration file must be rewritten per ATS_NEXT_STEPS_FOR_CLAUDE_CODE.md section 2).
begin;
do $$ begin if exists(select 1 from admin.organization_application oa join admin.application a using(application_id) where a.application_code='ATS') then raise exception 'ATS_ROLLBACK_REFUSED: organization entitlements exist'; end if; end $$;
delete from admin.application where application_code='ATS';
update admin.application_interface set is_navigable=true,updated_at=now() where application_id=(select application_id from admin.application where application_code='WFO') and interface_code in('WFO_ATS_OPENING','WFO_ATS_CANDIDATE','WFO_ATS_PIPELINE','WFO_ATS_INTERVIEW','WFO_ATS_OFFER');
commit; notify pgrst,'reload schema';
