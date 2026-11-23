-- Rollback for mfin_c14b3_01_opening_tb_staged_PROPOSED.sql
--
-- ⚠️ REFUSES WHILE ANY opening-tb STAGED JOB, PRESET OR SAVED MAPPING EXISTS (their history and configuration), and while
-- C14b-4 is applied (it replaces fn_mfin_import_center_job_params). Nothing is changed in either case. A committed
-- opening-tb job's journal is a real posting: reverse it on Journal Entries; this rollback does not touch journals.
--
-- Restores exactly what C14b-3 replaced, byte for byte (each body below is copied from the file that created it, and
-- PART 3 checks the md5s C14b-3 pinned): fn_mfin_import_center_screen, fn_mfin_import_center_job_json,
-- fn_mfin_import_stage, fn_mfin_import_commit (C14) and fn_mfin_import_mapping_problems, fn_mfin_import_template (C14b-1).
-- Removes what it added: the four new functions, the five import_stage_job columns and the new constraint, 'opening-tb'
-- in the three type constraints, and the IMPORT grants on MFIN_ACC_JOURNAL ledgered as 'C14b3'.
begin;

do $$
declare v_n bigint;
begin
  if to_regprocedure('mfin.fn_mfin_import_tb_check(bigint,uuid,date,jsonb)') is null then
    raise exception 'C14b-3 rollback refused: C14b-3 does not look applied. Nothing was changed.';
  end if;
  if to_regclass('mfin.migration_run') is not null then raise exception 'C14b-3 rollback refused: C14b-4 is applied; roll it back first. Nothing was changed.'; end if;
  select (select count(*) from mfin.import_stage_job where import_type = 'opening-tb') + (select count(*) from mfin.import_preset where import_type = 'opening-tb')
         + (select count(*) from mfin.import_mapping where import_type = 'opening-tb') into v_n;
  if v_n > 0 then raise exception 'C14b-3 rollback refused: % opening-tb job(s), preset(s) or mapping(s) exist (roll C14b-1s back first for presets). Nothing was changed.', v_n; end if;
  if exists (select 1 from mfin.migration_grant_ledger where migration_code not in ('C10', 'C10b', 'C14', 'C14b3')) then
    raise exception 'C14b-3 rollback refused: mfin.migration_grant_ledger has rows from later files. Nothing was changed.';
  end if;
end $$;

-- PART 1 — the replaced functions, as C14 and C14b-1 created them.
create or replace function mfin.fn_mfin_import_center_screen(p_type text)
returns text
language sql
immutable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select case p_type when 'customer' then 'MFIN_MI_CUSTOMER' when 'vendor' then 'MFIN_MO_VENDOR'
                     when 'project' then 'MFIN_ADM_PROJECT' when 'account' then 'MFIN_ADM_COA'
                     when 'open-ar' then 'MFIN_MI_INVOICE' when 'open-ap' then 'MFIN_MO_INVOICE' end
$function$;

create or replace function mfin.fn_mfin_import_center_job_json(p_job uuid)
returns jsonb
language sql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select jsonb_build_object('jobId', j.id, 'organizationId', j.organization_id, 'importType', j.import_type, 'status', j.status,
           'fileName', j.file_name, 'fileSha256', j.file_sha256, 'contentSha256', j.content_sha256, 'requestId', j.request_id,
           'total', j.total_rows, 'valid', j.valid_rows, 'rejected', j.rejected_rows,
           'stagedAt', j.staged_at, 'stagedBy', j.staged_by, 'expiresAt', j.expires_at,
           'expired', j.status = 'STAGED' and now() > j.expires_at,
           'canCommit', j.status = 'STAGED' and now() <= j.expires_at and j.rejected_rows = 0,
           'committedAt', j.committed_at, 'committedBy', j.committed_by, 'importJobId', j.import_job_id,
           'closedAt', j.closed_at, 'closedBy', j.closed_by, 'closeReason', j.close_reason)
  from mfin.import_stage_job j where j.id = p_job
$function$;

create or replace function mfin.fn_mfin_import_stage(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_type text;
  v_org bigint;
  v_actor uuid := auth.uid();
  v_rows jsonb;
  v_norm jsonb;
  v_hash text;
  v_file_hash text;
  v_file text;
  v_request uuid;
  v_job uuid;
  v_prev text;
  v_res jsonb;
  v_committed uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['importType', 'fileName', 'fileSha256', 'rows', 'requestId'], 'The import');
  v_type := lower(btrim(coalesce(p_payload->>'importType', '')));
  v_org := mfin.fn_mfin_import_center_gate(v_type);

  v_rows := p_payload->'rows';
  if v_rows is null or jsonb_typeof(v_rows) <> 'array' then raise exception 'The rows must be a list.' using errcode = 'invalid_parameter_value'; end if;
  if jsonb_array_length(v_rows) = 0 then raise exception 'The file has no rows to import.' using errcode = 'invalid_parameter_value'; end if;
  if jsonb_array_length(v_rows) > 5000 then
    raise exception 'At most 5,000 rows can be imported at once; this file has %. Split it.', jsonb_array_length(v_rows) using errcode = 'invalid_parameter_value';
  end if;
  if exists (select 1 from jsonb_array_elements(v_rows) r where jsonb_typeof(r) <> 'object') then
    raise exception 'Every row must be an object of field → value.' using errcode = 'invalid_parameter_value';
  end if;
  v_file := nullif(btrim(coalesce(p_payload->>'fileName', '')), '');
  if length(v_file) > 255 then raise exception 'The file name is longer than 255 characters.' using errcode = '23514'; end if;
  v_file_hash := lower(nullif(btrim(coalesce(p_payload->>'fileSha256', '')), ''));
  if v_file_hash is not null and v_file_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'fileSha256 must be the file''s SHA-256 as 64 hexadecimal characters.' using errcode = '23514';
  end if;
  v_request := nullif(p_payload->>'requestId', '')::uuid;

  -- Same caller, same requestId: the job already staged (D8).
  if v_request is not null then
    select j.id into v_job from mfin.import_stage_job j
    where j.organization_id = v_org and j.staged_by = v_actor and j.request_id = v_request;
    if v_job is not null then
      return jsonb_build_object('outcome', 'STAGED', 'alreadyStaged', true) || mfin.fn_mfin_import_center_job_json(v_job);
    end if;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('mfin.import:' || v_org, 0));   -- D10
  v_norm := mfin.fn_mfin_import_center_normalise(v_rows);
  v_hash := mfin.fn_mfin_import_center_content_hash(v_norm);                      -- D3

  select j.id into v_committed from mfin.import_stage_job j
  where j.organization_id = v_org and j.import_type = v_type and j.content_sha256 = v_hash and j.status = 'COMMITTED';
  if v_committed is not null then                                                    -- D4
    return mfin.fn_mfin_import_center_refuse(null, v_type, 'DUPLICATE_CONTENT',
      'This content was already imported (job ' || v_committed || '). Import creates records; it never imports the same file twice.',
      jsonb_build_object('contentSha256', v_hash, 'committedJobId', v_committed));
  end if;

  -- Validate exactly as the live import does, as a dry run: nothing is written (D11).
  v_prev := coalesce(current_setting('mfin.import_context', true), '');
  perform set_config('mfin.import_context', 'on', true);
  v_res := mfin.fn_mfin_import_stage_core(v_type, v_file, v_norm, true);
  perform set_config('mfin.import_context', v_prev, true);

  insert into mfin.import_stage_job (organization_id, import_type, file_name, file_sha256, content_sha256, request_id,
                                     total_rows, valid_rows, rejected_rows, staged_by, expires_at)
  values (v_org, v_type, v_file, v_file_hash, v_hash, v_request, (v_res->>'total')::int, (v_res->>'valid')::int,
          (v_res->>'rejected')::int, v_actor, now() + interval '7 days')
  returning id into v_job;
  insert into mfin.import_stage_row (job_id, organization_id, row_number, row_key, payload, stage_status, stage_issues)
  select v_job, v_org, (r->>'rowNumber')::int, r->>'key', v_norm->((r->>'rowNumber')::int - 1), r->>'status', coalesce(r->'issues', '[]'::jsonb)
  from jsonb_array_elements(v_res->'rows') r;

  perform mfin.fn_mfin_log_audit_event('IMPORT_STAGED', 'import_stage_job', v_job,
    jsonb_build_object('importType', v_type, 'fileName', v_file, 'contentSha256', v_hash,
                       'total', v_res->'total', 'valid', v_res->'valid', 'rejected', v_res->'rejected'));

  return jsonb_build_object('outcome', 'STAGED', 'alreadyStaged', false) || mfin.fn_mfin_import_center_job_json(v_job)
    || jsonb_build_object('rows', (select jsonb_agg(jsonb_build_object('rowNumber', (r->>'rowNumber')::int, 'key', r->>'key',
                                                                      'status', r->>'status', 'issues', r->'issues') order by (r->>'rowNumber')::int)
                                   from jsonb_array_elements(v_res->'rows') r));
end;
$function$;

create or replace function mfin.fn_mfin_import_commit(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_job uuid;
  v_type text;
  v_org bigint;
  v_actor uuid := auth.uid();
  j record;
  v_norm jsonb;
  v_prev text;
  v_res jsonb;
  v_failed boolean := false;
  v_committed uuid;
  v_out jsonb;
  v_bad int;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['jobId'], 'The commit request');
  v_job := nullif(p_payload->>'jobId', '')::uuid;
  if v_job is null then raise exception 'A job is required.' using errcode = 'null_value_not_allowed'; end if;
  -- The privilege depends on the job's type; reading the type first reveals nothing (the gate below refuses
  -- a job of another organization exactly like a missing one).
  select import_type into v_type from mfin.import_stage_job where id = v_job;
  v_org := mfin.fn_mfin_import_center_gate(coalesce(v_type, 'customer'));

  perform pg_advisory_xact_lock(hashtextextended('mfin.import:' || v_org, 0));   -- D10
  select * into j from mfin.import_stage_job where id = v_job for update;
  if j.id is null or j.organization_id <> v_org then
    raise exception 'That import does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;

  if j.status = 'COMMITTED' then                                                     -- D8
    return j.commit_result || jsonb_build_object('alreadyCommitted', true);
  end if;
  if j.status <> 'STAGED' then
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'NOT_STAGED',
      format('This import is %s, so it cannot be committed. Stage the file again.', j.status));
  end if;
  if now() > j.expires_at then                                                       -- D5
    update mfin.import_stage_job set status = 'EXPIRED', closed_at = now(), closed_by = v_actor,
           close_reason = 'Expired: staged ' || to_char(j.staged_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI "UTC"') || ', not committed within 7 days.'
     where id = v_job;
    update mfin.import_stage_row set payload = null where job_id = v_job;
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'EXPIRED',
      'This import was staged more than 7 days ago and has expired. Stage the file again.');
  end if;
  select k.id into v_committed from mfin.import_stage_job k
  where k.organization_id = v_org and k.import_type = j.import_type and k.content_sha256 = j.content_sha256 and k.status = 'COMMITTED';
  if v_committed is not null then                                                    -- D4
    update mfin.import_stage_job set status = 'FAILED', closed_at = now(), closed_by = v_actor,
           close_reason = 'The same content was already committed by job ' || v_committed || '.'
     where id = v_job;
    update mfin.import_stage_row set payload = null where job_id = v_job;
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'DUPLICATE_CONTENT',
      'This content was already imported (job ' || v_committed || '). Import creates records; it never imports the same file twice.',
      jsonb_build_object('committedJobId', v_committed));
  end if;

  select coalesce(jsonb_agg(r.payload order by r.row_number), '[]'::jsonb) into v_norm from mfin.import_stage_row r where r.job_id = v_job;
  if mfin.fn_mfin_import_center_content_hash(v_norm) <> j.content_sha256 then
    raise exception 'Internal: the staged rows of import % no longer match their content hash.', v_job;
  end if;

  -- Re-validate every row against current data and write them, all or none (D7).
  v_prev := coalesce(current_setting('mfin.import_context', true), '');
  begin
    perform set_config('mfin.import_context', 'on', true);
    v_res := mfin.fn_mfin_import_stage_core(j.import_type, j.file_name, v_norm, false);
    perform set_config('mfin.import_context', v_prev, true);
    if coalesce((v_res->>'rejected')::int, 0) + coalesce((v_res->>'failed')::int, 0) > 0
       or coalesce((v_res->>'created')::int, 0) <> j.total_rows then
      raise exception using errcode = 'P0001', message = 'c14-nothing-committed';
    end if;
  exception when raise_exception then
    if sqlerrm <> 'c14-nothing-committed' then raise; end if;
    v_failed := true;   -- every write of this attempt, including the live import's own history rows, is undone
  end;

  if v_failed then
    v_out := (select jsonb_agg(jsonb_build_object('rowNumber', (r->>'rowNumber')::int, 'key', r->>'key',
                 'status', case when r->>'status' = 'CREATED' then 'NOT_COMMITTED' else r->>'status' end,
                 'issues', case when r->>'status' = 'CREATED'
                                then jsonb_build_array(jsonb_build_object('code', 'NOT_COMMITTED', 'fieldKey', null,
                                       'message', 'This row is valid but was not written because other rows failed.'))
                                else r->'issues' end) order by (r->>'rowNumber')::int)
              from jsonb_array_elements(v_res->'rows') r);
    update mfin.import_stage_row s
       set commit_status = x->>'status', commit_issues = x->'issues', record_id = null, payload = null
      from jsonb_array_elements(v_out) x where s.job_id = v_job and s.row_number = (x->>'rowNumber')::int;
    v_bad := coalesce((v_res->>'rejected')::int, 0) + coalesce((v_res->>'failed')::int, 0);
    update mfin.import_stage_job set status = 'FAILED', closed_at = now(), closed_by = v_actor,
           close_reason = format('Commit re-validation failed: %s of %s row(s) rejected or failed; nothing was written.', v_bad, j.total_rows)
     where id = v_job;
    return mfin.fn_mfin_import_center_refuse(v_job, j.import_type, 'VALIDATION_FAILED',
      format('%s of %s row(s) failed when re-checked against current data. Nothing was imported.', v_bad, j.total_rows),
      jsonb_build_object('rows', v_out, 'rejected', (v_res->>'rejected')::int, 'failed', (v_res->>'failed')::int));
  end if;

  update mfin.import_stage_row s
     set commit_status = 'CREATED', commit_issues = '[]'::jsonb, record_id = (x->>'recordId')::uuid, payload = null
    from jsonb_array_elements(v_res->'rows') x where s.job_id = v_job and s.row_number = (x->>'rowNumber')::int;
  v_out := jsonb_build_object('outcome', 'COMMITTED', 'jobId', v_job, 'importType', j.import_type, 'status', 'COMMITTED',
             'importJobId', v_res->'jobId', 'total', j.total_rows, 'created', (v_res->>'created')::int,
             'rows', (select jsonb_agg(jsonb_build_object('rowNumber', (r->>'rowNumber')::int, 'key', r->>'key',
                                                          'status', 'CREATED', 'recordId', r->'recordId') order by (r->>'rowNumber')::int)
                      from jsonb_array_elements(v_res->'rows') r),
             'alreadyCommitted', false);
  update mfin.import_stage_job set status = 'COMMITTED', committed_at = now(), committed_by = v_actor,
         import_job_id = (v_res->>'jobId')::uuid, commit_result = v_out - 'alreadyCommitted'
   where id = v_job;
  perform mfin.fn_mfin_log_audit_event('IMPORT_COMMITTED', 'import_stage_job', v_job,
    jsonb_build_object('importType', j.import_type, 'contentSha256', j.content_sha256, 'created', (v_res->>'created')::int,
                       'importJobId', v_res->'jobId'));
  return v_out;
end;
$function$;

create or replace function mfin.fn_mfin_import_mapping_problems(p_type text, p_mapping jsonb, p_transforms jsonb)
returns text[]
language plpgsql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare
  v text[] := '{}';
  v_keys text[];
  v_t jsonb := coalesce(p_transforms, '{}'::jsonb);
  r record;
  e record;
begin
  select array_agg(s.field_key) into v_keys from mfin.fn_mfin_import_field_spec(p_type) s;
  if p_type not in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap') or v_keys is null then
    return array[format('unknown record type "%s"', coalesce(p_type, ''))];
  end if;

  if p_mapping is null or jsonb_typeof(p_mapping) <> 'object' then
    v := v || 'mapping must be an object: field → list of source column names'::text;
  else
    if pg_column_size(p_mapping) > 32768 then v := v || 'mapping is larger than 32 KB'::text; end if;
    for r in select key, value from jsonb_each(p_mapping) loop
      if not r.key = any (v_keys) then v := v || format('mapping: "%s" is not a %s field', r.key, p_type); end if;
      if jsonb_typeof(r.value) <> 'array' or jsonb_array_length(r.value) not between 1 and 10 then
        v := v || format('mapping.%s must list 1 to 10 source column names', r.key);
      elsif exists (select 1 from jsonb_array_elements(r.value) x
                    where jsonb_typeof(x) <> 'string' or btrim(x #>> '{}') = '' or length(x #>> '{}') > 200) then
        v := v || format('mapping.%s: each source column name must be non-empty text of at most 200 characters', r.key);
      end if;
    end loop;
  end if;

  if jsonb_typeof(v_t) <> 'object' then
    return v || 'transforms must be an object'::text;
  end if;
  if pg_column_size(v_t) > 32768 then v := v || 'transforms is larger than 32 KB'::text; end if;
  for r in select key from jsonb_object_keys(v_t) as key
           where key not in ('dateFormat', 'numberFormat', 'signConvention', 'headerRow', 'constants', 'valueMaps') loop
    v := v || format('transforms: unknown key "%s"', r.key);
  end loop;
  if v_t ? 'dateFormat' and (jsonb_typeof(v_t->'dateFormat') <> 'string' or v_t->>'dateFormat' not in
       ('YYYY-MM-DD', 'DD-MM-YYYY', 'DD/MM/YYYY', 'MM/DD/YYYY', 'DD.MM.YYYY', 'DD-MMM-YYYY', 'D-MMM-YY')) then
    v := v || format('transforms.dateFormat "%s" is not one of YYYY-MM-DD, DD-MM-YYYY, DD/MM/YYYY, MM/DD/YYYY, DD.MM.YYYY, DD-MMM-YYYY, D-MMM-YY', v_t->>'dateFormat');
  end if;
  if v_t ? 'numberFormat' and (jsonb_typeof(v_t->'numberFormat') <> 'string' or v_t->>'numberFormat' not in
       ('PLAIN', 'COMMA_GROUPED', 'INDIAN_GROUPED', 'DECIMAL_COMMA')) then
    v := v || format('transforms.numberFormat "%s" is not one of PLAIN, COMMA_GROUPED, INDIAN_GROUPED, DECIMAL_COMMA', v_t->>'numberFormat');
  end if;
  if v_t ? 'signConvention' and (jsonb_typeof(v_t->'signConvention') <> 'string' or v_t->>'signConvention' not in
       ('AS_IS', 'NEGATIVE_IS_CREDIT', 'DR_CR_SUFFIX', 'PARENTHESES_NEGATIVE')) then
    v := v || format('transforms.signConvention "%s" is not one of AS_IS, NEGATIVE_IS_CREDIT, DR_CR_SUFFIX, PARENTHESES_NEGATIVE', v_t->>'signConvention');
  end if;
  if v_t ? 'headerRow' and (jsonb_typeof(v_t->'headerRow') <> 'number' or (v_t->>'headerRow') !~ '^[0-9]+$'
                            or (v_t->>'headerRow')::int not between 1 and 50) then
    v := v || 'transforms.headerRow must be a whole number from 1 to 50'::text;
  end if;
  if v_t ? 'constants' then
    if jsonb_typeof(v_t->'constants') <> 'object' then v := v || 'transforms.constants must be an object: field → value'::text;
    else
      for r in select key, value from jsonb_each(v_t->'constants') loop
        if not r.key = any (v_keys) then v := v || format('transforms.constants: "%s" is not a %s field', r.key, p_type); end if;
        if jsonb_typeof(r.value) <> 'string' or length(r.value #>> '{}') > 500 then
          v := v || format('transforms.constants.%s must be text of at most 500 characters', r.key);
        end if;
        if jsonb_typeof(p_mapping) = 'object' and p_mapping ? r.key then
          v := v || format('"%s" is both mapped and given a constant; choose one', r.key);
        end if;
      end loop;
    end if;
  end if;
  if v_t ? 'valueMaps' then
    if jsonb_typeof(v_t->'valueMaps') <> 'object' then v := v || 'transforms.valueMaps must be an object: field → { source value → value }'::text;
    else
      for r in select key, value from jsonb_each(v_t->'valueMaps') loop
        if not r.key = any (v_keys) then v := v || format('transforms.valueMaps: "%s" is not a %s field', r.key, p_type); end if;
        if jsonb_typeof(r.value) <> 'object' or (select count(*) from jsonb_object_keys(r.value)) > 500
           or exists (select 1 from jsonb_each(r.value) x where jsonb_typeof(x.value) <> 'string') then
          v := v || format('transforms.valueMaps.%s must map source values to text, at most 500 entries', r.key);
        end if;
      end loop;
    end if;
  end if;

  -- Every required field is mapped or given a constant. (coalesce: with no constants, jsonb_typeof is null, and a
  -- null condition would silently skip the problem.)
  for e in select s.field_key from mfin.fn_mfin_import_field_spec(p_type) s where s.required loop
    if not coalesce(jsonb_typeof(p_mapping) = 'object' and p_mapping ? e.field_key, false)
       and not coalesce(jsonb_typeof(v_t->'constants') = 'object' and (v_t->'constants') ? e.field_key, false) then
      v := v || format('required field "%s" is neither mapped nor given a constant', e.field_key);
    end if;
  end loop;
  return v;
end;
$function$;

create or replace function mfin.fn_mfin_import_template(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_type text; v_rows jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['importType'], 'The template request');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_type := lower(nullif(btrim(coalesce(p_query->>'importType', '')), ''));
  if v_type is not null and v_type not in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap') then
    raise exception 'Unknown record type "%".', v_type using errcode = 'invalid_parameter_value';
  end if;
  select jsonb_agg(jsonb_build_object('importType', t.t,
           'fields', (select jsonb_agg(jsonb_build_object('key', s.field_key, 'required', s.required, 'maxLength', s.max_length, 'kind', s.kind) order by s.o)
                      from mfin.fn_mfin_import_field_spec(t.t) with ordinality as s(field_key, required, max_length, kind, o)),
           'csvHeader', (select string_agg(s.field_key, ',' order by s.o)
                         from mfin.fn_mfin_import_field_spec(t.t) with ordinality as s(field_key, required, max_length, kind, o)))
         order by t.o)
    into v_rows
  from unnest(array['customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap']) with ordinality as t(t, o)
  where v_type is null or t.t = v_type;
  return jsonb_build_object('templates', v_rows);
end;
$function$;

comment on function mfin.fn_mfin_import_stage(jsonb) is
  'C14: validate an import file exactly as the live import does and stage it (IMPORT on MFIN_ADM_IMPORT and on the record type''s screen). Writes no business record and no journal. Refuses content already committed.';
comment on function mfin.fn_mfin_import_commit(jsonb) is
  'C14: re-validate a staged import against current data and write every row, or none. Idempotent on a committed job. Refuses expired jobs and content already committed.';

-- PART 2 — what C14b-3 added.
drop function if exists mfin.fn_mfin_post_opening_balances_staged(jsonb);
drop function if exists mfin.fn_mfin_import_tb_check(bigint, uuid, date, jsonb);
drop function if exists mfin.fn_mfin_import_center_job_params(text, jsonb, bigint);
drop function if exists mfin.fn_mfin_import_center_field_spec(text);
alter table mfin.import_stage_job drop constraint chk_mfin_import_stage_job_state;
alter table mfin.import_stage_job add constraint chk_mfin_import_stage_job_state check (
    (status = 'STAGED' and committed_at is null and closed_at is null)
    or (status = 'COMMITTED' and committed_at is not null and committed_by is not null and import_job_id is not null and commit_result is not null)
    or (status in ('DISCARDED', 'EXPIRED', 'FAILED') and committed_at is null and closed_at is not null and btrim(coalesce(close_reason, '')) <> ''));
alter table mfin.import_stage_job drop constraint chk_mfin_import_stage_job_tb_params;
drop index if exists mfin.idx_mfin_import_stage_job_book;
alter table mfin.import_stage_job drop column journal_entry_id, drop column migration_run_id, drop column origin, drop column accounting_book_id, drop column as_of_date;
alter table mfin.import_stage_job drop constraint import_stage_job_import_type_check;
alter table mfin.import_stage_job add constraint import_stage_job_import_type_check check (import_type in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap'));
alter table mfin.import_preset drop constraint import_preset_import_type_check;
alter table mfin.import_preset add constraint import_preset_import_type_check check (import_type in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap'));
alter table mfin.import_mapping drop constraint import_mapping_import_type_check;
alter table mfin.import_mapping add constraint import_mapping_import_type_check check (import_type in ('customer', 'vendor', 'project', 'account', 'open-ar', 'open-ap'));
delete from admin.role_interface_privilege rip using mfin.migration_grant_ledger g
where g.migration_code = 'C14b3' and rip.role_id = g.role_id and rip.interface_id = g.interface_id and rip.privilege_id = g.privilege_id;
delete from mfin.migration_grant_ledger where migration_code = 'C14b3';

-- PART 3 — every restored body is the one C14b-3 found.
do $$
declare v_bad text;
begin
  select string_agg(x.sig || ' (' || coalesce(md5(p.prosrc), 'missing') || ')', ', ') into v_bad
  from (values ('mfin.fn_mfin_import_stage(jsonb)', 'c5e7b216bdcee5e655ddc57bd47085f0'),
               ('mfin.fn_mfin_import_commit(jsonb)', 'd8d9401bb4b857701ea34273ee30fdb0'),
               ('mfin.fn_mfin_import_center_screen(text)', 'eccd7e361b237e356a16e2798037204b'),
               ('mfin.fn_mfin_import_center_job_json(uuid)', 'fa25d3a65b87b74e54fe4deb581681f2'),
               ('mfin.fn_mfin_import_mapping_problems(text,jsonb,jsonb)', '2e9e217591d828cd02f515a979876f1a'),
               ('mfin.fn_mfin_import_template(jsonb)', 'dba3b622059dc1ced8a08ef75f858d52')) as x(sig, want)
  left join pg_proc p on p.oid = to_regprocedure(x.sig)
  where md5(p.prosrc) is distinct from x.want;
  if v_bad is not null then raise exception 'Rollback incomplete: not restored exactly: %.', v_bad; end if;
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'import_stage_job' and column_name = 'as_of_date')
     or to_regprocedure('mfin.fn_mfin_post_opening_balances_staged(jsonb)') is not null then
    raise exception 'Rollback incomplete: a C14b-3 object remains.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;
