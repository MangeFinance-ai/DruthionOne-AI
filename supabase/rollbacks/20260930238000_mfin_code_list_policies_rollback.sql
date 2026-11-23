-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK 20260930238000 — removes the five code list policies, returning
-- admin.code_list / admin.code_value to "RLS enabled, no policy" (nobody signed
-- in can read them), which is the state 20260930238000 found.
-- ═══════════════════════════════════════════════════════════════════════════════
begin;
do $r239$ begin
  -- 20260930239000 renames the create RPCs and wraps them; undo it first.
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is not null then
    raise exception 'ROLLBACK REFUSED: roll back 20260930239000 first.';
  end if;
end $r239$;
do $pre$ begin
  if current_user <> 'postgres' then raise exception 'ROLLBACK R0 REFUSED: run as postgres, not %.', current_user; end if;
end $pre$;
drop policy if exists mfin_code_list_select on admin.code_list;
drop policy if exists mfin_code_value_select on admin.code_value;
drop policy if exists mfin_code_value_insert on admin.code_value;
drop policy if exists mfin_code_value_update on admin.code_value;
drop policy if exists mfin_code_value_delete on admin.code_value;
do $post$ begin
  if exists (select 1 from pg_policies where schemaname = 'admin' and tablename in ('code_list','code_value') and permissive = 'PERMISSIVE') then
    raise exception 'ROLLBACK FAILED: a code list policy survives.';
  end if;
  raise notice 'ROLLBACK 20260930238000 COMPLETE.';
end $post$;
commit;
