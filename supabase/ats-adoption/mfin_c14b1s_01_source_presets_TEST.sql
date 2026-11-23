-- C14b-1s — rolled-back test of the source-system presets.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-1s must be applied. Every preset passes the shape check and maps every required field of
-- its record type. A USER with IMPORT on MFIN_ADM_IMPORT (an OWNER or ACCOUNTANT first, else an MFIN_ADMIN, and the
-- message says which was skipped and why).
-- STEP 2, as that user: fn_mfin_import_presets per source system returns TALLY, QBO, QBD, NETSUITE, XERO six each and
-- BILLCOM four, all COMMUNITY, CSV and XLSX; the account presets carry account-type value maps onto MFin's six types; a
-- mapping saved from QBO_OPEN_AR (as is) is accepted and records the preset it is based on.
--   ERROR: C14b-1s TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-1s TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-1s TEST FAILED: <what>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b1st.target', 'ZAPPOS', true);

create function pg_temp.c14b1st_reason(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  if admin.fn_session_must_change_password() is true then return 'password change pending'; end if;
  -- ⚠️ admin.fn_session_account_usable(), the check every MFIN RPC makes since 20261007210000 (Auth account usable). NOT
  --    mfin.fn_mfin_is_active_app_user(): 20261007220000 dropped it with admin.app_user, so the repo holds no current body.
  if not admin.fn_session_account_usable() then return 'auth account not usable'; end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s', coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_org, array['MFIN_ADM_IMPORT'], 'IMPORT') then return 'lacks IMPORT on MFIN_ADM_IMPORT'; end if;
  return null;
end $$;

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14b1st.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  c record; v_reason text; v_user uuid; v_roles text; v_admin uuid; v_admin_roles text; v_why text := ''; v_admin_why text := ''; v_bad text;
begin
  if v_org is null then raise exception 'C14b-1s TEST FAILED: c14b1st.target must be ZAPPOS or AMAZON.'; end if;
  if not exists (select 1 from mfin.import_preset where source_system <> 'GENERIC_CSV') then raise exception 'C14b-1s TEST FAILED: C14b-1s is not applied.'; end if;
  select string_agg(preset_code, ', ') into v_bad from mfin.import_preset
  where coalesce(cardinality(mfin.fn_mfin_import_mapping_problems(import_type, mapping, transforms)), 0) > 0;
  if v_bad is not null then raise exception 'C14b-1s TEST FAILED: presets failing the shape check: %.', v_bad; end if;
  select string_agg(p.preset_code || ':' || s.field_key, ', ') into v_bad
  from mfin.import_preset p cross join lateral mfin.fn_mfin_import_center_field_spec(p.import_type) s
  where p.source_system <> 'GENERIC_CSV' and s.required and not p.mapping ? s.field_key and not coalesce(p.transforms -> 'constants', '{}'::jsonb) ? s.field_key;
  if v_bad is not null then raise exception 'C14b-1s TEST FAILED: required fields not mapped: %.', v_bad; end if;

  for c in
    select ur.auth_user_id as uid, string_agg(distinct ro.role_code::text, ',' order by ro.role_code::text) as roles,
           bool_or(ro.role_code::text in ('OWNER', 'ACCOUNTANT')) as preferred, bool_or(ro.role_code::text = 'MFIN_ADMIN') as admin
    from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null group by 1 order by 1
  loop
    v_reason := pg_temp.c14b1st_reason(c.uid, v_org);
    if c.preferred then
      if v_reason is null and v_user is null then v_user := c.uid; v_roles := c.roles; elsif v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    elsif c.admin then
      if v_reason is null and v_admin is null then v_admin := c.uid; v_admin_roles := c.roles; elsif v_reason is not null then v_admin_why := v_admin_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c14b1st.preferred', (v_user is not null)::text, true);
  perform set_config('c14b1st.why', coalesce(nullif(v_why, ''), 'nobody holds the OWNER or ACCOUNTANT role in this organization'), true);
  if v_user is null then v_user := v_admin; v_roles := v_admin_roles; end if;
  if v_user is null then
    raise exception 'C14b-1s TEST STOPPED (rolled back, nothing saved): nobody in org % holds IMPORT on Import. OWNER/ACCOUNTANT: %. MFIN_ADMIN: %', v_org, current_setting('c14b1st.why'), coalesce(nullif(v_admin_why, ''), 'none');
  end if;
  perform set_config('c14b1st.user', v_user::text, true);
  perform set_config('c14b1st.roles', v_roles, true);
end $$;

set local role authenticated;
do $$
declare r jsonb; v_counts jsonb := '{}'::jsonb; v_src text; v_bad text; v_preset jsonb; s jsonb;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b1st.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b1st.user'), true);
  foreach v_src in array array['TALLY', 'QBO', 'QBD', 'NETSUITE', 'XERO', 'BILLCOM'] loop
    r := mfin.fn_mfin_import_presets(jsonb_build_object('sourceSystem', v_src));
    v_counts := v_counts || jsonb_build_object(v_src, jsonb_array_length(r->'rows'));
    if jsonb_array_length(r->'rows') <> (case v_src when 'BILLCOM' then 4 else 6 end)
       or exists (select 1 from jsonb_array_elements(r->'rows') e where e->>'confidence' <> 'COMMUNITY') then
      raise exception 'C14b-1s TEST FAILED: % presets are %.', v_src, r;
    end if;
    if v_src <> 'BILLCOM' then
      select string_agg(k.key || '→' || k.value, ', ') into v_bad
      from jsonb_array_elements(r->'rows') e cross join lateral jsonb_each_text(coalesce(e->'transforms'->'valueMaps'->'type', '{}'::jsonb)) k
      where e->>'importType' = 'account' and k.value not in ('ASSET', 'LIABILITY', 'EQUITY', 'REVENUE', 'EXPENSE', 'COST_OF_REVENUE');
      if v_bad is not null or not exists (select 1 from jsonb_array_elements(r->'rows') e where e->>'importType' = 'account' and e->'transforms'->'valueMaps'->'type' is not null) then
        raise exception 'C14b-1s TEST FAILED: % account type map is missing or maps to a non-MFin type: %.', v_src, coalesce(v_bad, 'missing');
      end if;
    end if;
  end loop;
  select e into v_preset from jsonb_array_elements(mfin.fn_mfin_import_presets('{"sourceSystem":"QBO","importType":"open-ar"}'::jsonb)->'rows') e limit 1;
  s := mfin.fn_mfin_import_mapping_save(jsonb_build_object('importType', 'open-ar', 'name', 'C14b-1s test ' || left(md5(random()::text), 6),
         'mapping', v_preset->'mapping', 'transforms', v_preset->'transforms', 'basedOnPresetCode', 'QBO_OPEN_AR'));
  if s->>'outcome' <> 'SAVED' or s->>'basedOnPresetCode' <> 'QBO_OPEN_AR' then raise exception 'C14b-1s TEST FAILED: saving a mapping from QBO_OPEN_AR returned %.', s; end if;
  raise exception 'C14b-1s TEST PASSED (rolled back, nothing saved): as % (%): every preset passes the shape check and maps every required field; presets per source %; all COMMUNITY; account types map onto MFin''s six; a mapping saved from QBO_OPEN_AR.% REPORT: %',
    current_setting('c14b1st.user'), current_setting('c14b1st.roles'), v_counts,
    case when current_setting('c14b1st.preferred')::boolean then '' else ' OWNER/ACCOUNTANT not exercised: ' || current_setting('c14b1st.why') end,
    jsonb_pretty(jsonb_build_object('counts', v_counts, 'savedMapping', s->'mappingId'));
end $$;

rollback;
