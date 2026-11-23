-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930238000  —  MFIN: code lists are readable again (payment methods)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- FOUND BY A LIVE BROWSER TEST (2026-09-24), signed in as an MFIN tenant admin:
-- Money In → Payment → "Record payment" is disabled with "Configure a payment
-- method before recording a payment." — although 20260930230000 seeded the
-- PAYMENT_METHOD list (Wire, Check, Credit card, Cash, ACH / UPI, NEFT, RTGS,
-- IMPS) for every MFIN organization.
--
-- CAUSE. `admin.code_list` and `admin.code_value` have RLS ENABLED and NO
-- POLICY on the live database, so every signed-in user reads zero rows. The
-- policies 20260913100000 wrote (mfin_code_list_select, mfin_code_value_*) are
-- not there — the tables were later re-homed in `admin` and the policies did
-- not come with them. The Code Lists screen shows nothing for the same reason.
-- (Record payment worked before only because the payment form used to fall back
-- to a hardcoded method list; production readiness removed that fallback.)
--
-- FIX. The 20260913100000 policies, re-created in the fast routed form of
-- 20260930235000 (one privilege lookup per statement, not per row):
--   code_list  SELECT  any active app user (list DEFINITIONS are global)
--   code_value SELECT  global values, or the caller's organizations where they
--                      hold READ on Code Lists OR on either Payment screen (the
--                      payment forms need the PAYMENT_METHOD values; a clerk
--                      who records payments need not administer code lists)
--   code_value INSERT / UPDATE / DELETE  MFIN_ADM_CODELIST CREATE/UPDATE/DELETE,
--                      exactly as 20260913100000 (code_list stays read-only).
--
-- APPLY:    after 20260930235000, as postgres
-- ROLLBACK: supabase/rollbacks/20260930238000_mfin_code_list_policies_rollback.sql
-- VERIFY:   supabase/probes/mfin_code_list_policies_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

do $pre$
begin
  if current_user <> 'postgres' then raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %.', current_user; end if;
  if to_regprocedure('mfin.fn_mfin_privileged_orgs(text[],text)') is null
     or to_regprocedure('mfin.fn_mfin_is_active_app_user()') is null then
    raise exception 'PREFLIGHT P1 FAILED: apply 20260930235000 first.';
  end if;
  if to_regclass('admin.code_list') is null or to_regclass('admin.code_value') is null then
    raise exception 'PREFLIGHT P2 FAILED: admin.code_list / admin.code_value not found.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'admin' and tablename in ('code_list','code_value')
             and policyname not like 'mfin\_code\_%') then
    raise exception 'PREFLIGHT P3 FAILED: code_list/code_value carry policies this migration does not know. Review them first.';
  end if;
  raise notice 'PREFLIGHT PASSED.';
end $pre$;

alter table admin.code_list enable row level security;
alter table admin.code_value enable row level security;

drop policy if exists mfin_code_list_select on admin.code_list;
create policy mfin_code_list_select on admin.code_list
  for select to authenticated
  using ((select mfin.fn_mfin_is_active_app_user()));

drop policy if exists mfin_code_value_select on admin.code_value;
create policy mfin_code_value_select on admin.code_value
  for select to authenticated
  using (
    (organization_id is null and (select mfin.fn_mfin_is_active_app_user()))
    or organization_id = any ((select mfin.fn_mfin_privileged_orgs(
         array['MFIN_ADM_CODELIST','MFIN_MI_PAYMENT','MFIN_MO_PAYMENT'], 'READ'))::bigint[]));

drop policy if exists mfin_code_value_insert on admin.code_value;
create policy mfin_code_value_insert on admin.code_value
  for insert to authenticated
  with check (organization_id = any ((select mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_CODELIST'], 'CREATE'))::bigint[]));

drop policy if exists mfin_code_value_update on admin.code_value;
create policy mfin_code_value_update on admin.code_value
  for update to authenticated
  using      (organization_id = any ((select mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_CODELIST'], 'UPDATE'))::bigint[]))
  with check (organization_id = any ((select mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_CODELIST'], 'UPDATE'))::bigint[]));

drop policy if exists mfin_code_value_delete on admin.code_value;
create policy mfin_code_value_delete on admin.code_value
  for delete to authenticated
  using (organization_id = any ((select mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_CODELIST'], 'DELETE'))::bigint[]));

do $post$
begin
  if (select count(*) from pg_policies where schemaname = 'admin' and tablename = 'code_list') <> 1
     or (select count(*) from pg_policies where schemaname = 'admin' and tablename = 'code_value') <> 4 then
    raise exception 'POST-CONDITION FAILED: expected 1 code_list and 4 code_value policies.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'admin' and tablename in ('code_list','code_value')
             and 'anon' = any (roles)) then
    raise exception 'POST-CONDITION FAILED: a code list policy applies to anon.';
  end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
