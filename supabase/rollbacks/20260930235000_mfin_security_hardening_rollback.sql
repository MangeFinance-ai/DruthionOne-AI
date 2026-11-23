-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK of 20260930235000_mfin_security_hardening
-- ═══════════════════════════════════════════════════════════════════════════════
-- · Every policy and routine is put back EXACTLY as saved in
--   mfin.security_hardening_backup (so they call admin.fn_has_interface_privilege_in_org
--   again and stop checking the MFIN licence and the app user's status).
-- · The guard triggers and helpers are dropped; the backup table is dropped last.
-- · GRANTS ARE NOT RE-WIDENED. The revoked anon grants and the authenticated
--   writes on tables without a write policy were never usable (RLS refused
--   them); putting them back would only re-open the defence-in-depth gap.
-- ⚠️ Roll back in reverse order: a later migration that redefined one of the
--    routed routines would be overwritten by the saved (older) definition.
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
  if to_regclass('mfin.security_hardening_backup') is null then
    raise exception 'ROLLBACK R1 REFUSED: no backup table — 20260930235000 does not look applied. Nothing was changed.';
  end if;
  -- Later migrations outside `mfin` that build on these helpers (20260930238000
  -- puts them on admin.code_list / admin.code_value) must be rolled back first.
  if exists (select 1 from pg_policies where schemaname <> 'mfin'
             and (coalesce(qual, '') || coalesce(with_check, '')) ~ 'fn_mfin_privileged_orgs\(|fn_mfin_has_privilege\(') then
    raise exception 'ROLLBACK R2 REFUSED: policies outside mfin use the 235000 helpers (roll back 20260930238000 first). Nothing was changed.';
  end if;
end $pre$;

do $restore$
declare r record; v_table text; v_policy text; v_n int := 0;
begin
  for r in select * from mfin.security_hardening_backup where kind = 'policy' loop
    v_table := split_part(r.object_name, '.', 1);
    v_policy := substr(r.object_name, length(v_table) + 2);
    if not exists (select 1 from pg_policies where schemaname = 'mfin' and tablename = v_table and policyname = v_policy) then
      continue;   -- dropped since by a later rollback; nothing to restore
    end if;
    if r.using_expr is not null and r.check_expr is not null then
      execute format('alter policy %I on mfin.%I using (%s) with check (%s)', v_policy, v_table, r.using_expr, r.check_expr);
    elsif r.using_expr is not null then
      execute format('alter policy %I on mfin.%I using (%s)', v_policy, v_table, r.using_expr);
    else
      execute format('alter policy %I on mfin.%I with check (%s)', v_policy, v_table, r.check_expr);
    end if;
    v_n := v_n + 1;
  end loop;
  for r in select * from mfin.security_hardening_backup where kind = 'function' loop
    if to_regprocedure(r.object_name) is null then continue; end if;
    execute r.definition;
    v_n := v_n + 1;
  end loop;
  raise notice 'RESTORED: % object(s).', v_n;
end $restore$;

-- Policies created AFTER this migration on tables kept as history by a later
-- rollback (e.g. mfin.period_status_event) have no saved original: they are
-- rewritten from the once-per-statement form back to the per-row oracle.
do $later$
declare r record; v_q text;
begin
  for r in select tablename, policyname, qual from pg_policies
           where schemaname = 'mfin' and coalesce(qual, '') like '%fn_mfin_privileged_orgs(%' and with_check is null
             and not exists (select 1 from mfin.security_hardening_backup b
                             where b.kind = 'policy' and b.object_name = tablename || '.' || policyname) loop
    v_q := regexp_replace(r.qual,
      '\(([A-Za-z0-9_.]+) = ANY \(\( SELECT mfin\.fn_mfin_privileged_orgs\((.*?)\) AS fn_mfin_privileged_orgs\)::bigint\[\]\)\)',
      'admin.fn_has_interface_privilege_in_org(\1, \2)', 'g');
    execute format('alter policy %I on mfin.%I using (%s)', r.policyname, r.tablename, v_q);
  end loop;
end $later$;

drop trigger if exists trg_mfin_guard_document_sequence on mfin.document_sequence;
drop trigger if exists trg_mfin_guard_accounting_period on mfin.accounting_period;
drop trigger if exists trg_mfin_guard_account on mfin.account;
drop trigger if exists trg_mfin_guard_legal_entity on mfin.legal_entity;
drop function if exists mfin.fn_mfin_guard_document_sequence();
drop function if exists mfin.fn_mfin_guard_accounting_period();
drop function if exists mfin.fn_mfin_guard_account();
drop function if exists mfin.fn_mfin_guard_legal_entity();

do $post0$
declare v_bad text;
begin
  select string_agg(tablename || '.' || policyname, ', ') into v_bad from pg_policies
  where schemaname = 'mfin' and (coalesce(qual, '') || coalesce(with_check, '')) ~ 'fn_mfin_has_privilege\(|fn_mfin_privileged_orgs\(';
  if v_bad is not null then raise exception 'ROLLBACK FAILED: policies still use fn_mfin_has_privilege (no saved original): %', v_bad; end if;
  select string_agg(oid::regprocedure::text, ', ') into v_bad from pg_proc
  where pronamespace = 'mfin'::regnamespace and prosrc ~ 'fn_mfin_has_privilege\(|fn_mfin_privileged_orgs\(' and proname not in ('fn_mfin_has_privilege', 'fn_mfin_privileged_orgs');
  if v_bad is not null then raise exception 'ROLLBACK FAILED: routines still use fn_mfin_has_privilege (no saved original): %', v_bad; end if;
end $post0$;

drop function if exists mfin.fn_mfin_privileged_orgs(text[], text);
drop function if exists mfin.fn_mfin_has_privilege(bigint, text[], text);
drop function if exists mfin.fn_mfin_org_entitled(bigint);
drop table mfin.security_hardening_backup;

do $post$ begin raise notice 'ROLLBACK COMPLETE.'; end $post$;
commit;
