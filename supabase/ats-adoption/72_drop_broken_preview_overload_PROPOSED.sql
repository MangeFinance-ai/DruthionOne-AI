-- PROPOSED -- NOT APPLIED. Round 5 (file 72): remove the broken four-argument overload of wfo.fn_preview_my_leave_request.
-- Records itself in supabase_migrations.schema_migrations as 20261112284000 (name drop_broken_preview_overload).
-- THE DEFECT (found 11 Nov 2026 from "Your balance could not be checked" on Apply for leave, with the type and its entitlement in place):
--   production has TWO overloads, fn_preview_my_leave_request(uuid,date,date) -> jsonb (works) and fn_preview_my_leave_request(uuid,date,date,text) -> table (an old draft: it checks the interface 'WFO_LEAVE',
--   which does not exist, and calls wfo.fn_calculate_working_days, which does not exist). The app calls the function with three named arguments; the four-argument overload has a default for its last one, so both
--   match and PostgREST refuses the call as ambiguous. It is the same fault file 65 removed from fn_submit_my_leave_request. The app never sends a half-day flag to the preview.
-- FIX: save the old definition in wfo.c72_backup and drop ONLY the four-argument overload. Nothing else is touched. After this the preview answers, and a missing holiday calendar is reported as such.
-- The drop is refused unless the overload really is the broken one (it still names the missing function) and the working three-argument overload exists.
begin;

do $preflight$
declare v_def text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112284000') then raise exception 'PREVIEW_DRIFT: ledger row 20261112284000 already exists; this file is already applied. Nothing was changed.'; end if;
  if to_regclass('wfo.c72_backup') is not null then raise exception 'PREVIEW_DRIFT: wfo.c72_backup already exists. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_preview_my_leave_request(uuid,date,date)') is null then raise exception 'PREVIEW_DRIFT: the working three-argument preview is missing. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_preview_my_leave_request(uuid,date,date,text)') is null then raise exception 'PREVIEW_DRIFT: the four-argument overload is already gone. Nothing was changed.'; end if;
  v_def := pg_get_functiondef(to_regprocedure('wfo.fn_preview_my_leave_request(uuid,date,date,text)'));
  if v_def not like '%fn_calculate_working_days%' or to_regprocedure('wfo.fn_calculate_working_days(date,date,uuid,numeric)') is not null then
    raise exception 'PREVIEW_DRIFT: the four-argument overload is not the broken draft this file was written against. Nothing was changed.'; end if;
end $preflight$;

create table wfo.c72_backup (name text primary key, def text not null);
revoke all on table wfo.c72_backup from public, anon, authenticated;
insert into wfo.c72_backup values ('wfo.fn_preview_my_leave_request(uuid,date,date,text)', pg_get_functiondef(to_regprocedure('wfo.fn_preview_my_leave_request(uuid,date,date,text)')));

drop function wfo.fn_preview_my_leave_request(uuid, date, date, text);

do $postcheck$
begin
  if (select count(*) from pg_proc where proname = 'fn_preview_my_leave_request' and pronamespace = 'wfo'::regnamespace) <> 1 then raise exception 'PREVIEW_POSTCHECK: expected exactly one preview function. Rolling back.'; end if;
  if not has_function_privilege('authenticated', 'wfo.fn_preview_my_leave_request(uuid,date,date)', 'execute') or has_function_privilege('anon', 'wfo.fn_preview_my_leave_request(uuid,date,date)', 'execute') then
    raise exception 'PREVIEW_POSTCHECK: the three-argument preview does not have the intended ACL. Rolling back.'; end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112284000', 'drop_broken_preview_overload');
commit;
