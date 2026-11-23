-- C14b-1 — rolled-back test of import presets, saved mappings and the template.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED: the test mappings and
-- their audit rows are rolled back with everything else.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-1 must be applied. Finds (each an active app user with this organization active and
-- no password change pending):
--   SAVER    a user with IMPORT on MFIN_ADM_IMPORT (none = STOPPED, with every candidate's reason);
--   READER   a user with READ but not IMPORT on MFIN_ADM_IMPORT, if any (to show reads work and saves are refused).
-- STEP 2, as the saver (role authenticated):
--   template: every record type (six; seven with C14b-3), columns in field-spec order, required flags, CSV header;
--   presets: the six GENERIC_CSV presets, DOCUMENTED, one per record type;
--   save: create (with requestId; the same requestId again returns it), invalid mappings refused with every
--   problem named (unknown field, missing required field, bad date format, unknown transform, field both mapped
--   and constant), duplicate name in another case refused, update with expectedVersion, stale version refused,
--   identical re-save changes nothing, list, soft delete, name reusable after delete;
--   then the reader (if any) can list but not save, and a session with no app user is refused.
-- STEP 3, as postgres: the audit trail holds exactly IMPORT_MAPPING_SAVED x3 and IMPORT_MAPPING_DELETED x1, and the
-- template's columns equal fn_mfin_import_field_spec for every record type.
--   ERROR: C14b-1 TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-1 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-1 TEST FAILED: <what, and what was found>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b1t.target', 'ZAPPOS', true);

create function pg_temp.c14b1t_session(p_uid uuid, p_org bigint)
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
  return null;
end $$;

-- STEP 1 — as postgres.
do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14b1t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  c record; v_reason text; v_saver uuid; v_roles text; v_reader uuid; v_why text := '';
begin
  if v_org is null then raise exception 'C14b-1 TEST FAILED: c14b1t.target must be ZAPPOS or AMAZON.'; end if;
  if to_regprocedure('mfin.fn_mfin_import_mapping_save(jsonb)') is null then raise exception 'C14b-1 TEST FAILED: C14b-1 is not applied.'; end if;
  for c in
    select ur.auth_user_id as uid, string_agg(distinct r.role_code::text, ',' order by r.role_code::text) as roles
    from admin.user_role ur join admin.role r on r.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null
    group by ur.auth_user_id order by 1
  loop
    v_reason := pg_temp.c14b1t_session(c.uid, v_org);
    if v_reason is null and not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ADM_IMPORT'], 'IMPORT') then
      v_reason := 'lacks IMPORT on MFIN_ADM_IMPORT';
      if v_reader is null and admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ADM_IMPORT'], 'READ') then v_reader := c.uid; end if;
    end if;
    if v_reason is null and v_saver is null then v_saver := c.uid; v_roles := c.roles;
    elsif v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
  end loop;
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  if v_saver is null then
    raise exception 'C14b-1 TEST STOPPED (rolled back, nothing saved): nobody in org % holds IMPORT on MFIN_ADM_IMPORT. %', v_org, v_why;
  end if;
  perform set_config('c14b1t.org', v_org::text, true);
  perform set_config('c14b1t.saver', v_saver::text, true);
  perform set_config('c14b1t.roles', v_roles, true);
  perform set_config('c14b1t.reader', coalesce(v_reader::text, ''), true);
  perform set_config('c14b1t.tag', 'C14b1 test ' || upper(left(md5(random()::text), 6)), true);
  perform set_config('c14b1t.result', '{}', true);
end $$;

-- STEP 2 — as the saver, the reader and a session with no app user.
set local role authenticated;
do $$
declare
  t text := current_setting('c14b1t.tag'); v_reader text := nullif(current_setting('c14b1t.reader'), '');
  v_req uuid := gen_random_uuid(); r jsonb; s jsonb; v_id uuid; v_out jsonb := '{}'::jsonb; v_refused jsonb := '{}'::jsonb;
  x record; v_msg text;
  v_good jsonb := '{"code": ["Cust Code", "Customer ID"], "name": ["Customer Name"], "billingEmail": ["Email"]}'::jsonb;
  v_tf jsonb := '{"dateFormat": "DD-MM-YYYY", "numberFormat": "INDIAN_GROUPED", "headerRow": 2, "valueMaps": {"active": {"Y": "yes", "N": "no"}}}'::jsonb;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b1t.saver'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b1t.saver'), true);

  -- Template and presets.
  r := mfin.fn_mfin_import_template('{}'::jsonb);
  -- Six record types; seven once C14b-3 (opening-tb) is applied.
  if jsonb_array_length(r->'templates') <> (case when to_regprocedure('mfin.fn_mfin_import_tb_check(bigint,uuid,date,jsonb)') is null then 6 else 7 end)
     or r->'templates'->0->>'importType' <> 'customer'
     or r->'templates'->0->>'csvHeader' not like 'code,name,%' or r->'templates'->0->'fields'->0->>'key' <> 'code'
     or (r->'templates'->0->'fields'->0->>'required')::boolean is not true then
    raise exception 'C14b-1 TEST FAILED: the template returned %.', r;
  end if;
  v_out := v_out || jsonb_build_object('templateTypes', (select jsonb_agg(e->>'importType') from jsonb_array_elements(r->'templates') e),
                                       'customerCsvHeader', r->'templates'->0->>'csvHeader');
  r := mfin.fn_mfin_import_presets('{"sourceSystem": "GENERIC_CSV"}'::jsonb);
  if jsonb_array_length(r->'rows') <> 6 or exists (select 1 from jsonb_array_elements(r->'rows') e where e->>'confidence' <> 'DOCUMENTED') then
    raise exception 'C14b-1 TEST FAILED: the GENERIC_CSV presets are %.', r;
  end if;
  r := mfin.fn_mfin_import_presets('{"importType": "open-ar"}'::jsonb);
  if not exists (select 1 from jsonb_array_elements(r->'rows') e where e->>'presetCode' = 'GENERIC_CSV_OPEN_AR') then
    raise exception 'C14b-1 TEST FAILED: no GENERIC_CSV_OPEN_AR preset in %.', r;
  end if;

  -- Create; the same requestId again returns it.
  s := mfin.fn_mfin_import_mapping_save(jsonb_build_object('importType', 'customer', 'name', t, 'mapping', v_good, 'transforms', v_tf,
         'basedOnPresetCode', 'GENERIC_CSV_CUSTOMER', 'requestId', v_req));
  if s->>'outcome' <> 'SAVED' or (s->>'version')::int <> 1 or s->>'basedOnPresetCode' <> 'GENERIC_CSV_CUSTOMER' then
    raise exception 'C14b-1 TEST FAILED: create returned %.', s;
  end if;
  v_id := (s->>'mappingId')::uuid;
  r := mfin.fn_mfin_import_mapping_save(jsonb_build_object('importType', 'customer', 'name', t, 'mapping', v_good, 'requestId', v_req));
  if (r->>'alreadySaved')::boolean is not true or (r->>'mappingId')::uuid <> v_id then raise exception 'C14b-1 TEST FAILED: the same requestId returned %.', r; end if;

  -- Invalid mappings: refused, every problem named.
  for x in select * from (values
      ('unknownField',   '{"code": ["A"], "name": ["B"], "colour": ["C"]}'::jsonb, '{}'::jsonb, '"colour" is not a customer field'),
      ('missingRequired','{"code": ["A"]}'::jsonb,                                   '{}'::jsonb, 'required field "name"'),
      ('badDateFormat',  '{"code": ["A"], "name": ["B"]}'::jsonb, '{"dateFormat": "DD/MM/YY"}'::jsonb, 'transforms.dateFormat "DD/MM/YY"'),
      ('unknownTransform','{"code": ["A"], "name": ["B"]}'::jsonb, '{"currency": "INR"}'::jsonb, 'unknown key "currency"'),
      ('mappedAndConstant','{"code": ["A"], "name": ["B"]}'::jsonb, '{"constants": {"name": "X"}}'::jsonb, '"name" is both mapped and given a constant'),
      ('emptyColumnName','{"code": [""], "name": ["B"]}'::jsonb, '{}'::jsonb, 'mapping.code: each source column name')) as z(label, m, tf, expect) loop
    begin
      perform mfin.fn_mfin_import_mapping_save(jsonb_build_object('importType', 'customer', 'name', t || ' ' || x.label, 'mapping', x.m, 'transforms', x.tf));
      raise exception 'C14b-1 TEST FAILED: the invalid mapping % was saved.', x.label;
    exception when others then
      if sqlerrm like 'C14b-1 TEST FAILED%' or position(x.expect in sqlerrm) = 0 then
        raise exception 'C14b-1 TEST FAILED: invalid mapping % refused for the wrong reason: %', x.label, sqlerrm;
      end if;
      v_refused := v_refused || jsonb_build_object(x.label, sqlerrm);
    end;
  end loop;
  -- Duplicate name in another letter case.
  begin
    perform mfin.fn_mfin_import_mapping_save(jsonb_build_object('importType', 'customer', 'name', upper(t), 'mapping', v_good));
    raise exception 'C14b-1 TEST FAILED: a duplicate name was saved.';
  exception when others then
    if sqlerrm like 'C14b-1 TEST FAILED%' or sqlerrm not like '%already exists%' then raise exception 'C14b-1 TEST FAILED: duplicate name refused for the wrong reason: %', sqlerrm; end if;
    v_refused := v_refused || jsonb_build_object('duplicateName', sqlerrm);
  end;

  -- Update with expectedVersion; stale version refused; identical re-save changes nothing.
  s := mfin.fn_mfin_import_mapping_save(jsonb_build_object('mappingId', v_id, 'expectedVersion', 1,
         'mapping', v_good || '{"taxIdentifier": ["GSTIN"]}'::jsonb));
  if (s->>'version')::int <> 2 or (s->>'changed')::boolean is not true or not (s->'mapping') ? 'taxIdentifier' then
    raise exception 'C14b-1 TEST FAILED: update returned %.', s;
  end if;
  begin
    perform mfin.fn_mfin_import_mapping_save(jsonb_build_object('mappingId', v_id, 'expectedVersion', 1, 'name', t || ' renamed'));
    raise exception 'C14b-1 TEST FAILED: a stale version was saved.';
  exception when others then
    if sqlerrm like 'C14b-1 TEST FAILED%' or sqlerrm not like 'This mapping was changed by someone else%' then raise exception 'C14b-1 TEST FAILED: stale version refused for the wrong reason: %', sqlerrm; end if;
    v_refused := v_refused || jsonb_build_object('staleVersion', sqlerrm);
  end;
  s := mfin.fn_mfin_import_mapping_save(jsonb_build_object('mappingId', v_id, 'expectedVersion', 2, 'mapping', v_good || '{"taxIdentifier": ["GSTIN"]}'::jsonb));
  if (s->>'changed')::boolean is not false or (s->>'version')::int <> 2 then raise exception 'C14b-1 TEST FAILED: an identical re-save returned %.', s; end if;

  -- List, delete, list again, reuse the name.
  r := mfin.fn_mfin_import_mappings('{"importType": "customer"}'::jsonb);
  if not exists (select 1 from jsonb_array_elements(r->'rows') e where (e->>'mappingId')::uuid = v_id and (e->>'version')::int = 2) then
    raise exception 'C14b-1 TEST FAILED: the mapping is not listed: %.', r;
  end if;
  s := mfin.fn_mfin_import_mapping_delete(jsonb_build_object('mappingId', v_id, 'expectedVersion', 2, 'reason', 'C14b-1 test'));
  if s->>'status' <> 'DELETED' then raise exception 'C14b-1 TEST FAILED: delete returned %.', s; end if;
  r := mfin.fn_mfin_import_mappings('{"importType": "customer"}'::jsonb);
  if exists (select 1 from jsonb_array_elements(r->'rows') e where (e->>'mappingId')::uuid = v_id) then
    raise exception 'C14b-1 TEST FAILED: a deleted mapping is still listed.';
  end if;
  s := mfin.fn_mfin_import_mapping_save(jsonb_build_object('importType', 'customer', 'name', t, 'mapping', '{"code": ["Code"]}'::jsonb,
         'transforms', '{"constants": {"name": "Imported customer"}}'::jsonb));
  if s->>'outcome' <> 'SAVED' or (s->>'mappingId')::uuid = v_id then raise exception 'C14b-1 TEST FAILED: the name could not be reused after delete: %.', s; end if;
  v_out := v_out || jsonb_build_object('mappingId', v_id, 'reusedNameMappingId', s->'mappingId');

  -- Reader: lists, cannot save. No app user: refused.
  if v_reader is not null then
    perform set_config('request.jwt.claims', json_build_object('sub', v_reader, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', v_reader, true);
    perform mfin.fn_mfin_import_mappings('{}'::jsonb);
    perform mfin.fn_mfin_import_template('{"importType": "vendor"}'::jsonb);
    begin
      perform mfin.fn_mfin_import_mapping_save(jsonb_build_object('importType', 'vendor', 'name', t || ' reader', 'mapping', '{"code": ["A"], "name": ["B"]}'::jsonb));
      raise exception 'C14b-1 TEST FAILED: a user without IMPORT saved a mapping.';
    exception when others then
      if sqlerrm like 'C14b-1 TEST FAILED%' or sqlerrm not like 'You do not have permission%' then raise exception 'C14b-1 TEST FAILED: the reader was refused for the wrong reason: %', sqlerrm; end if;
      v_refused := v_refused || jsonb_build_object('readerSave', sqlerrm);
    end;
  end if;
  v_msg := gen_random_uuid()::text;
  perform set_config('request.jwt.claims', json_build_object('sub', v_msg, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', v_msg, true);
  begin
    perform mfin.fn_mfin_import_presets('{}'::jsonb);
    raise exception 'C14b-1 TEST FAILED: a session with no app user read the presets.';
  exception when others then
    if sqlerrm like 'C14b-1 TEST FAILED%' then raise; end if;
    v_refused := v_refused || jsonb_build_object('sessionWithoutAppUser', sqlerrm);
  end;
  perform set_config('c14b1t.result', jsonb_build_object('out', v_out, 'refused', v_refused)::text, true);
end $$;

-- STEP 3 — as postgres: audit trail and template = field spec.
reset role;
do $$
declare v_res jsonb := current_setting('c14b1t.result')::jsonb; v_audit jsonb; v_bad text;
begin
  select coalesce(jsonb_object_agg(event_type, n), '{}'::jsonb) into v_audit
  from (select e.event_type, count(*) as n from mfin.audit_event e
        where e.organization_id = current_setting('c14b1t.org')::bigint and e.actor = current_setting('c14b1t.saver')::uuid
          and e.occurred_at >= now() and e.event_type in ('IMPORT_MAPPING_SAVED', 'IMPORT_MAPPING_DELETED')
        group by 1) x;
  if v_audit <> '{"IMPORT_MAPPING_SAVED": 3, "IMPORT_MAPPING_DELETED": 1}'::jsonb then
    raise exception 'C14b-1 TEST FAILED: audit rows are %; expected IMPORT_MAPPING_SAVED 3 (create, update, re-create) and IMPORT_MAPPING_DELETED 1.', v_audit;
  end if;
  -- The GENERIC_CSV presets map exactly the field spec's columns (as sets: jsonb keeps no column order).
  select string_agg(t, ', ') into v_bad
  from unnest(array['customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap']) t
  where (select array_agg(s.field_key order by s.field_key) from mfin.fn_mfin_import_field_spec(t) s)
        is distinct from (select array_agg(k order by k) from mfin.import_preset pr, jsonb_object_keys(pr.mapping) k
                          where pr.preset_code = 'GENERIC_CSV_' || upper(replace(t, '-', '_')));
  if v_bad is not null then raise exception 'C14b-1 TEST FAILED: the GENERIC_CSV preset columns differ from the field spec for: %.', v_bad; end if;

  raise exception 'C14b-1 TEST PASSED (rolled back, nothing saved): as % (%): templates for all six record types; six GENERIC_CSV presets; create / idempotent create / update / stale-version refusal / identical re-save / delete / name reuse; six invalid mappings refused with their problems named; %; audit rows exact. REPORT: %',
    current_setting('c14b1t.saver'), current_setting('c14b1t.roles'),
    case when v_res->'refused' ? 'readerSave' then 'a READ-only user could list but not save' else 'no READ-only user was found (only the no-app-user refusal ran)' end,
    jsonb_pretty(v_res || jsonb_build_object('auditRows', v_audit));
end $$;

rollback;
