-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930237000  —  MFIN: make the policy privilege lookup fast for tenant users
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- FOUND BY A LIVE BROWSER TEST (2026-09-24), signed in as an MFIN tenant admin
-- (MFINADMIN in Druthion Operations): the Money In page hung on "Loading live
-- finance data…" with a dozen PostgREST reads still pending after 10 seconds.
--
-- CAUSE. Every MFIN policy (20260930235000) reads
--     organization_id = ANY ((SELECT mfin.fn_mfin_privileged_orgs(codes, priv))::bigint[])
-- and fn_mfin_privileged_orgs cost ~270 ms per call for that user — while each
-- of its parts costs < 10 ms. The planner pushed the two expensive predicates
-- (the licence check and the privilege oracle) DOWN into the `candidates` union,
-- so they ran once per `user_role` ROW instead of once per organization. A
-- tenant admin holds one user_role row PER INTERFACE (40 for this user), so the
-- oracle ran 40 times per query. Measured live, same user, same answer ({3}):
--     current body               272 ms
--     candidates AS MATERIALIZED   5 ms
-- The fixtures behind 235000's timing used users with few user_role rows, which
-- is why it did not show there. A page issues 20–50 such reads, so 270 ms each
-- queued behind the project's small connection pool is the observed hang.
--
-- FIX. The same function, the same answer, with `candidates` materialized (the
-- DISTINCT organizations first, the expensive checks once per organization).
-- Nothing else changes: no policy, grant or signature.
--
-- APPLY:    after 20260930235000 (and 236000), as postgres
-- ROLLBACK: supabase/rollbacks/20260930237000_mfin_privileged_orgs_perf_rollback.sql
-- VERIFY:   supabase/probes/mfin_privileged_orgs_perf_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

do $pre$
begin
  if current_user <> 'postgres' then raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %.', current_user; end if;
  if to_regprocedure('mfin.fn_mfin_privileged_orgs(text[],text)') is null then
    raise exception 'PREFLIGHT P1 FAILED: apply 20260930235000 first.';
  end if;
  raise notice 'PREFLIGHT PASSED.';
end $pre$;

create or replace function mfin.fn_mfin_privileged_orgs(p_interface_codes text[], p_privilege_code text default 'READ')
returns bigint[]
language sql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
  with me as (select au.user_id from admin.app_user au where au.auth_user_id = auth.uid() and au.status = true limit 1),
  -- ⚠️ MATERIALIZED ON PURPOSE (20260930237000). Without it the planner pushes the
  --    two checks below into this union and runs them once per user_role ROW (one
  --    row per interface: 40+ for a tenant admin) — 270 ms instead of 5 ms per
  --    policy evaluation. Do not "simplify" this away.
  candidates as materialized (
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
  if position('materialized' in lower(pg_get_functiondef('mfin.fn_mfin_privileged_orgs(text[],text)'::regprocedure))) = 0 then
    raise exception 'POST-CONDITION FAILED: candidates is not materialized.';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated')
     and not has_function_privilege('authenticated', 'mfin.fn_mfin_privileged_orgs(text[],text)', 'execute') then
    raise exception 'POST-CONDITION FAILED: authenticated lost EXECUTE (every MFIN policy would fail).';
  end if;
  if exists (select 1 from pg_roles where rolname = 'anon')
     and has_function_privilege('anon', 'mfin.fn_mfin_privileged_orgs(text[],text)', 'execute') then
    raise exception 'POST-CONDITION FAILED: anon can execute fn_mfin_privileged_orgs.';
  end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
