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
