-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK 20260930237000 — restores fn_mfin_privileged_orgs exactly as
-- 20260930235000 defined it (same answer, slow for users with many user_role rows).
-- ═══════════════════════════════════════════════════════════════════════════════
begin;
do $r239$ begin
  -- 20260930239000 renames the create RPCs and wraps them; undo it first.
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is not null then
    raise exception 'ROLLBACK REFUSED: roll back 20260930239000 first.';
  end if;
end $r239$;

do $pre$
begin
  if current_user <> 'postgres' then raise exception 'ROLLBACK R0 REFUSED: run as postgres, not %.', current_user; end if;
  if to_regprocedure('mfin.fn_mfin_privileged_orgs(text[],text)') is null then
    raise exception 'ROLLBACK R1 REFUSED: fn_mfin_privileged_orgs does not exist.';
  end if;
end $pre$;

create or replace function mfin.fn_mfin_privileged_orgs(p_interface_codes text[], p_privilege_code text default 'READ')
returns bigint[]
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  with me as (select au.user_id from admin.app_user au where au.auth_user_id = auth.uid() and au.status = true limit 1),
  candidates as (
    -- arms 1-2 of the oracle need a user_role row in the organization; arm 3
    -- (Platform Root) reaches every organization
    select distinct ur.organization_id from admin.user_role ur join me on me.user_id = ur.user_id where ur.status = true
    union
    select o.organization_id from admin.organization o, me where admin.fn_user_holds_admin_role(me.user_id))
  select coalesce(array_agg(c.organization_id order by c.organization_id), '{}'::bigint[])
  from candidates c
  where mfin.fn_mfin_org_entitled(c.organization_id)
    and admin.fn_has_interface_privilege_in_org(c.organization_id, p_interface_codes, p_privilege_code)
$$;

do $post$
begin
  if position('materialized' in lower(pg_get_functiondef('mfin.fn_mfin_privileged_orgs(text[],text)'::regprocedure))) > 0 then
    raise exception 'ROLLBACK FAILED: the materialized body survived.';
  end if;
  raise notice 'ROLLBACK 20260930237000 COMPLETE.';
end $post$;

commit;
