-- Rollback for 20260930301000_wfo_audit_trigger_null_argv_fix.sql.
--
-- Restores wfo.fn_wfo_employee_personal_stamp_audit() to its exact pre-fix body (md5-guarded: a function changed since 20260930301000 was
-- applied is refused, not overwritten). No trigger, grant or other object is touched -- 20260930301000 changed nothing but this one
-- function's body.
--
-- ⚠️ REINTRODUCES THE LIVE DEFECT this migration fixed: after this rollback, wfo.fn_update_my_profile's first-time personal-info save (and
--    any other UPDATE that fires trg_wfo_employee_personal_stamp_audit, the zero-argument binding) raises 22004 again. Roll back only if the
--    fix itself is the problem.
--
-- Safe to run when 20260930301000 was never applied: the guard accepts either body.

begin;

do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_wfo_employee_personal_stamp_audit()');
  if v_md5 is null then raise exception 'Rollback guard: wfo.fn_wfo_employee_personal_stamp_audit() does not exist.'; end if;
  if v_md5 <> '9a52bafe8d7ef7118a8a895208813e88' and v_md5 <> 'fd4ba03ae0cd3209884079d1b34fd63b' then
    raise exception 'Rollback guard: wfo.fn_wfo_employee_personal_stamp_audit has been changed since 20260930301000 (current md5 %). Restoring the pre-fix body would overwrite that change.', v_md5;
  end if;
end $$;

-- The exact pre-fix body, captured live via pg_get_functiondef before 20260930301000 was written.
CREATE OR REPLACE FUNCTION wfo.fn_wfo_employee_personal_stamp_audit()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_user_id bigint := admin.fn_caller_user_id();
  v_col     text;
begin
  if tg_op = 'INSERT' then
    new.created_by := v_user_id;
    new.created_at := now();
  else
    if new.organization_id is distinct from old.organization_id then
      raise exception '%.organization_id is immutable.', tg_table_name using errcode = '23514';
    end if;
    foreach v_col in array tg_argv loop
      if (to_jsonb(new) ->> v_col) is distinct from (to_jsonb(old) ->> v_col) then
        raise exception '%.% is immutable.', tg_table_name, v_col using errcode = '23514';
      end if;
    end loop;
    new.created_by := old.created_by;
    new.created_at := old.created_at;
  end if;
  new.updated_by := v_user_id;
  new.updated_at := now();
  return new;
end;
$function$;

do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_wfo_employee_personal_stamp_audit()');
  if v_md5 <> 'fd4ba03ae0cd3209884079d1b34fd63b' then
    raise exception 'Rollback post-condition failed: wfo.fn_wfo_employee_personal_stamp_audit is not back at its pre-fix body (md5 %).', v_md5;
  end if;
end $$;

commit;
