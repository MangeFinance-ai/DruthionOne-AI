-- TEST ONLY — runs after ats_commands_gaps_test.sql (reuses its ats_test helpers). Added by the Task C mutation check
-- for a mutation the existing suite did not detect. Same convention: one DO block per test, then `select 'PASS: <name>'`.

-- @test reserve_vendor_quota_cross_tenant_P0002
-- Removing `organization_id = v_org` from fn_reserve_vendor_quota's quota lookup went undetected: the only cross-tenant
-- coverage was via authenticated, which no longer has EXECUTE. Called as postgres with an org-2 caller's claim
-- (b_recruiter holds ATS_VENDOR:UPDATE in org 2), org A's quota must stay invisible and untouched.
do $$
declare v_rev int; v_n int; e text;
begin
  perform ats_test.t_admin();
  select revision, consumed_count into v_rev, v_n from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000040';
  perform set_config('request.jwt.claim.sub', 'bbbbbbbb-0000-0000-0000-000000000001', true);
  e := ats_test.t_err(format('select ats.fn_reserve_vendor_quota(%L,%L,%s)',
         '0000000a-0000-0000-0000-000000000010', '0000000a-0000-0000-0000-000000000001', v_rev));
  raise notice 'org-2 caller reserving org A quota -> %', e;
  if split_part(e, '|', 1) <> 'P0002' then raise exception 'expected P0002 got %', e; end if;
  perform ats_test.t_admin();
  if (select (revision, consumed_count) from ats.vendor_requisition_quota where id = '0000000a-0000-0000-0000-000000000040')
     is distinct from (v_rev, v_n) then raise exception 'org A quota changed'; end if;
end $$;
select 'PASS: reserve_vendor_quota_cross_tenant_P0002';
