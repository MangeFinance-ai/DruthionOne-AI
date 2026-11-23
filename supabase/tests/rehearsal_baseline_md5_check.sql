-- REHEARSAL STEP R3 -- baseline drift check. READ-ONLY: it reads pg_proc and raises; it writes nothing.
--
-- Proves the rehearsal copy still has, for each of the 25 functions Backend Phase 1 replaces, exactly the body the
-- rollback was generated against (md5 of prosrc with CR stripped, the same measure the migration ledger cannot give
-- us). If ANY differs, live has moved since the rollback pre-images were captured: STOP, re-capture, regenerate.
--
--   psql "$REHEARSAL_DB_URL" -v ON_ERROR_STOP=1 -f supabase/tests/rehearsal_baseline_md5_check.sql
--
-- Generated from the pre-migration md5s embedded in
-- supabase/rollbacks/20260930230000_auth_uuid_identity_core_rollback.sql (STEP 0).
do $$
declare
  r record;
  v_cur text;
  v_bad integer := 0;
begin
  for r in
    select * from (values
      ('admin.fn_approve_user_creation_request(bigint)', 'aab62c0cf3993c032a4dcf6a90c921c9'),
      ('admin.fn_assign_access(bigint[],bigint[],bigint)', '9598e37f7642dcc727d4b7baf359a1fd'),
      ('admin.fn_authorized_organizations()', '937e924239dd9da0bd536a5e82cad299'),
      ('admin.fn_caller_organization_id()', '3c806dd607264a10c8afc282dcf99601'),
      ('admin.fn_can_access_organization(bigint)', 'aca8fea19e95bebeec48c5211c50e50b'),
      ('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])', '23a5e80a051b6159ca31e8e66104d604'),
      ('admin.fn_create_app_user_profile(uuid,bigint,text,text,text,text,bigint)', 'ad32637a1dee49fcbddc7c0a14ff208f'),
      ('admin.fn_current_user_role_codes()', '435a50d1895c9b2ec27976b7307622f7'),
      ('admin.fn_grant_application_admin_access_core(bigint,bigint)', '772f76949525767e4b71b5cbab456428'),
      ('admin.fn_has_interface_privilege_in_org(bigint,text[],text)', '0fff2ffea9ea2abd03ab9b4410497f85'),
      ('admin.fn_is_confirmed_administrator()', 'c6dfa3a7186c2b64d37ae52be02ce0cc'),
      ('admin.fn_may_impersonate_in_org(bigint,bigint)', 'f2e42ffdb67951623c445782b61debf4'),
      ('admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)', 'ad711b386070268f42a460c429107ffd'),
      ('admin.fn_provision_app_user_from_request(bigint)', 'c37b72ef3689bcbb0e88aa57fd8365a3'),
      ('admin.fn_reject_user_creation_request(bigint,text)', '583e323b72c7113e15603a70c4c73f79'),
      ('admin.fn_remove_access(bigint,bigint,bigint)', '73d6ed90f1aceb22a00bc09b9d6235f5'),
      ('admin.fn_set_user_organization_membership_status(bigint,bigint,boolean)', 'e60516eae32ec9d54345b1994ce21138'),
      ('admin.fn_submit_user_creation_request(bigint,bigint,bigint,text,text,text,text,text,text,text,bigint,date,uuid)', '92263f5743af240519a3b64f376bbb76'),
      ('admin.fn_submit_user_creation_request_with_assignments(text,text,text,text,text,text,text,bigint,date,jsonb)', 'ee1689d512dc8c2a8225c49d87822536'),
      ('admin.fn_switch_application(bigint)', 'ee4c574e993d06a621aff6773d4be5d1'),
      ('admin.fn_switch_organization(bigint)', '24320eee4fc864a2af8d9cfa08fb0778'),
      ('admin.fn_sync_role_holders(bigint)', 'ac11fb4fcf6f9f43e842c8ee045060a4'),
      ('wfo.fn_current_employee_id()', '685cc68c2517d11a77eebef9a1683dbd'),
      ('wfo.fn_hire_employee(jsonb)', 'cc1d41d3532c320b9220b8fda08eb79b'),
      ('wfo.fn_link_employee_login(uuid,bigint)', 'a3cc6702536ae8feb3e55fb2508c3875')
    ) as v(fn, pre_md5)
  loop
    select md5(replace(p.prosrc, E'\r', '')) into v_cur from pg_proc p where p.oid = to_regprocedure(r.fn);
    if v_cur is null then
      raise warning 'MISSING  %', r.fn;
      v_bad := v_bad + 1;
    elsif v_cur <> r.pre_md5 then
      raise warning 'DRIFTED  % (current %, expected %)', r.fn, v_cur, r.pre_md5;
      v_bad := v_bad + 1;
    end if;
  end loop;
  if v_bad > 0 then
    raise exception 'Baseline check FAILED: % of 25 functions are missing or differ from the captured pre-migration bodies.', v_bad;
  end if;
  raise notice 'Baseline check passed: all 25 functions match the captured pre-migration bodies.';
end $$;
