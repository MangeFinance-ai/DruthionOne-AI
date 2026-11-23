CREATE OR REPLACE FUNCTION mfin.fn_mfin_read_org(p_interface text)
 RETURNS bigint
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare v_org bigint;
begin
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  -- ⚠️ ONE code, never an array of alternatives: the helper ORs its array.
  if not mfin.fn_mfin_has_privilege(v_org, array[p_interface], 'READ') then
    raise exception 'You do not have permission to view this in the current organization.' using errcode = '42501';
  end if;
  return v_org;
end $function$
