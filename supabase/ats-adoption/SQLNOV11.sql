-- SQLNOV11: the ONLY pending script. Files 41 to 70 are already applied in production. Run the two sections below IN ORDER, one at a time.
--   File 71 (ledger 20261112283000): an organization admin may adjust their own leave balance. Needs file 69 (applied).
--   File 72 (ledger 20261112284000): drops a broken duplicate of the leave-preview function that made Apply for leave show "Could not load".
-- Each section has its own preflight; a repeat is refused with "Nothing was changed". Not parse-checked or run against a database before this file was written.

-- ======================================================================
-- FILE 71
-- ======================================================================
-- PROPOSED -- NOT APPLIED. Round 5 (file 71): an ORGANIZATION ADMIN may adjust their OWN leave balance (opening balance, carry forward, adjustment).
-- Records itself in supabase_migrations.schema_migrations as 20261112283000 (name org_admin_adjust_own_leave). Needs file 69 (wfo.fn_caller_is_org_admin).
-- OWNER'S RULE (11 Nov 2026): an organization admin edits anything with full access. Production refused "You cannot adjust your own leave balance." (42501) when an org admin tried it.
-- HOW (same as file 69): wfo.fn_adjust_leave_balance(uuid,uuid,integer,text,numeric,text,uuid) is re-created from its OWN live definition with one textual change:
--   "if p_employee_id = wfo.fn_current_employee_id() then"  becomes  "if p_employee_id = wfo.fn_current_employee_id() and not wfo.fn_caller_is_org_admin(v_org) then".
--   The guard must occur EXACTLY ONCE in the live text or nothing is changed. Every other check (privilege, same organization, reason, amount rules, idempotency) is untouched. Everyone else is refused as before.
-- Old definition saved in wfo.c71_backup. ACL unchanged by CREATE OR REPLACE.
begin;

do $preflight$
declare v_def text; v_guard constant text := 'if p_employee_id = wfo.fn_current_employee_id() then';
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112283000') then raise exception 'ADJSELF_DRIFT: ledger row 20261112283000 already exists; this file is already applied. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_caller_is_org_admin(bigint)') is null then raise exception 'ADJSELF_DRIFT: file 69 is not applied (wfo.fn_caller_is_org_admin is missing). Nothing was changed.'; end if;
  if to_regclass('wfo.c71_backup') is not null then raise exception 'ADJSELF_DRIFT: wfo.c71_backup already exists. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_adjust_leave_balance(uuid,uuid,integer,text,numeric,text,uuid)') is null then raise exception 'ADJSELF_DRIFT: wfo.fn_adjust_leave_balance does not exist. Nothing was changed.'; end if;
  v_def := pg_get_functiondef(to_regprocedure('wfo.fn_adjust_leave_balance(uuid,uuid,integer,text,numeric,text,uuid)'));
  if (length(v_def) - length(replace(v_def, v_guard, ''))) / length(v_guard) <> 1 then raise exception 'ADJSELF_DRIFT: the own-record guard does not occur exactly once. Send the live definition. Nothing was changed.'; end if;
  if v_def !~ 'v_org' or v_def like '%fn_caller_is_org_admin%' then raise exception 'ADJSELF_DRIFT: the function has no v_org variable or is already patched. Nothing was changed.'; end if;
end $preflight$;

create table wfo.c71_backup (name text primary key, def text not null);
revoke all on table wfo.c71_backup from public, anon, authenticated;
insert into wfo.c71_backup values ('wfo.fn_adjust_leave_balance(uuid,uuid,integer,text,numeric,text,uuid)', pg_get_functiondef(to_regprocedure('wfo.fn_adjust_leave_balance(uuid,uuid,integer,text,numeric,text,uuid)')));

do $patch$
declare v_def text := pg_get_functiondef(to_regprocedure('wfo.fn_adjust_leave_balance(uuid,uuid,integer,text,numeric,text,uuid)'));
begin
  execute replace(v_def, 'if p_employee_id = wfo.fn_current_employee_id() then', 'if p_employee_id = wfo.fn_current_employee_id() and not wfo.fn_caller_is_org_admin(v_org) then');
end $patch$;

do $postcheck$
begin
  if (select prosrc from pg_proc where oid = to_regprocedure('wfo.fn_adjust_leave_balance(uuid,uuid,integer,text,numeric,text,uuid)')) not like '%not wfo.fn_caller_is_org_admin(v_org)%' then
    raise exception 'ADJSELF_POSTCHECK: the function was not patched. Rolling back.';
  end if;
  if has_function_privilege('anon', 'wfo.fn_adjust_leave_balance(uuid,uuid,integer,text,numeric,text,uuid)', 'execute') then raise exception 'ADJSELF_POSTCHECK: anon can execute the function. Rolling back.'; end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112283000', 'org_admin_adjust_own_leave');
commit;

-- ======================================================================
-- FILE 72
-- ======================================================================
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

-- ======================================================================
-- READ-ONLY CHECKS (after both)
-- ======================================================================
-- 1. adjust function carries the org-admin exception (expected: true)
select (select prosrc from pg_proc where oid = 'wfo.fn_adjust_leave_balance(uuid,uuid,integer,text,numeric,text,uuid)'::regprocedure) like '%not wfo.fn_caller_is_org_admin(v_org)%' as patched;
-- 2. exactly one preview function (expected: 1)
select count(*) from pg_proc where proname = 'fn_preview_my_leave_request' and pronamespace = 'wfo'::regnamespace;
-- 3. ledger rows (expected: 2 rows)
select version, name from supabase_migrations.schema_migrations where version in ('20261112283000', '20261112284000') order by 1;
-- 4. in the app: Apply for leave now answers; with no holiday calendar it says so plainly, and after a US holiday calendar exists it shows the working days and balance.
