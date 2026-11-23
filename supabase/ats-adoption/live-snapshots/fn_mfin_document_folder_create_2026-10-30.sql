-- LIVE production definition of mfin.fn_mfin_document_folder_create(jsonb), captured read-only with pg_get_functiondef on 2026-10-30.
-- md5(prosrc) = e5faa53fef7d77e3e917178d99186553 (expected e5faa53fef7d77e3e917178d99186553). Reference snapshot only: do not apply this file.

CREATE OR REPLACE FUNCTION mfin.fn_mfin_document_folder_create(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_name text;
  v_type text;
  v_parent uuid;
  v_fy uuid;
  v_quarter int;
  v_id uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload,
    array['folderName', 'folderTypeCode', 'parentFolderId', 'fiscalYearId', 'quarterNumber'], 'The folder');
  -- Authenticated, active app user, active organization, CREATE on MFIN_DOC_VAULT.
  v_org := mfin.fn_mfin_write_org('MFIN_DOC_VAULT', 'CREATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  v_name := nullif(btrim(coalesce(p_payload->>'folderName', '')), '');
  v_type := coalesce(upper(nullif(btrim(coalesce(p_payload->>'folderTypeCode', '')), '')), 'GENERAL');
  v_parent := nullif(p_payload->>'parentFolderId', '')::uuid;
  v_fy := nullif(p_payload->>'fiscalYearId', '')::uuid;
  v_quarter := nullif(p_payload->>'quarterNumber', '')::int;

  if v_name is null then raise exception 'A folder name is required.' using errcode = 'null_value_not_allowed'; end if;
  if length(v_name) > 120 or v_name ~ '[/\\[:cntrl:]]' then
    raise exception 'The folder name must be at most 120 characters with no slashes or control characters.' using errcode = '23514';
  end if;
  if v_type !~ '^[A-Z][A-Z0-9_]{1,39}$' then
    raise exception 'folderTypeCode must be an upper-case code such as GENERAL or TAX.' using errcode = '23514';
  end if;
  if v_quarter is not null and (v_quarter not between 1 and 4 or v_fy is null) then
    raise exception 'quarterNumber must be 1 to 4 and needs a fiscalYearId.' using errcode = '23514';
  end if;
  if v_fy is not null and not exists (select 1 from mfin.fiscal_year fy join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
                                      where fy.id = v_fy and fc.organization_id = v_org) then
    raise exception 'That fiscal year does not belong to the current organization.' using errcode = 'foreign_key_violation';
  end if;
  if v_parent is not null and not exists (select 1 from mfin.document_folder f where f.id = v_parent and f.organization_id = v_org and f.status = 'ACTIVE') then
    raise exception 'That parent folder does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if exists (select 1 from mfin.document_folder f
             where f.organization_id = v_org and f.status <> 'DELETED' and f.parent_folder_id is not distinct from v_parent
               and lower(btrim(f.folder_name)) = lower(v_name)) then
    raise exception 'A folder named "%" already exists here.', v_name using errcode = '23505';
  end if;

  insert into mfin.document_folder (organization_id, parent_folder_id, folder_name, folder_type_code, fiscal_year_id,
                                    quarter_number, created_by, updated_by)
  values (v_org, v_parent, v_name, v_type, v_fy, v_quarter, v_actor, v_actor)
  returning id into v_id;

  perform mfin.fn_mfin_log_audit_event('FOLDER_CREATED', 'document_folder', v_id,
    jsonb_build_object('name', v_name, 'parentFolderId', v_parent, 'folderTypeCode', v_type));

  return jsonb_build_object('folderId', v_id, 'name', v_name, 'status', 'ACTIVE');
end;
$function$;
