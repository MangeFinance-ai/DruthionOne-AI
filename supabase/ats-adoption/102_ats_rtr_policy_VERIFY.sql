-- Static pins for 102_ats_rtr_policy_PROPOSED.sql. Read-only. Prints '102 verify OK'.
do $$
declare t text; v_ft text; v_ps text;
begin
  foreach t in array array['org_setting','org_setting_event'] loop
    if to_regclass('ats.' || t) is null then raise exception 'FAIL: ats.% missing', t; end if;
    if not (select relrowsecurity and relforcerowsecurity from pg_class where oid = ('ats.' || t)::regclass) then raise exception 'FAIL: % RLS', t; end if;
    if has_table_privilege('authenticated', 'ats.' || t, 'insert') or has_table_privilege('authenticated', 'ats.' || t, 'update') or has_table_privilege('authenticated', 'ats.' || t, 'delete') then raise exception 'FAIL: a client can write %', t; end if;
    if has_table_privilege('anon', 'ats.' || t, 'select') then raise exception 'FAIL: anon reads %', t; end if;
  end loop;
  if (select column_default from information_schema.columns where table_schema = 'ats' and table_name = 'org_setting' and column_name = 'rtr_required') <> 'false' then raise exception 'FAIL: default must be false (internal phase)'; end if;
  if has_function_privilege('authenticated', 'ats.fn_rtr_required(bigint)', 'execute') or has_function_privilege('anon', 'ats.fn_rtr_required(bigint)', 'execute') then raise exception 'FAIL: fn_rtr_required is callable by clients'; end if;
  if has_function_privilege('anon', 'ats.fn_set_rtr_policy(boolean)', 'execute') or not has_function_privilege('authenticated', 'ats.fn_set_rtr_policy(boolean)', 'execute') then raise exception 'FAIL: fn_set_rtr_policy ACL'; end if;
  v_ft := pg_get_functiondef('ats.fn_transition_stage(uuid,integer,text,text)'::regprocedure);
  v_ps := pg_get_functiondef('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)'::regprocedure);
  if v_ft !~ 'RTR_DONE\x27 and ats\.fn_rtr_required\(v_org\) and not exists' then raise exception 'FAIL: fn_transition_stage is not policy-aware'; end if;
  if v_ps !~ 'if not found and ats\.fn_rtr_required\(v_org\) then raise exception' then raise exception 'FAIL: fn_prepare_submission is not policy-aware'; end if;
  if v_ps !~ 'case when v_rtr\.id is null then null else jsonb_build_object' then raise exception 'FAIL: the snapshot would carry an empty rtr object'; end if;
  if v_ps !~ 'revoked_at is null' then raise exception 'FAIL: the RTR link no longer requires an unrevoked authorization'; end if;
end $$;
select '102 verify OK';
