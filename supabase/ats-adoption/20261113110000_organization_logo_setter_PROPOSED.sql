-- PROPOSED -- NOT APPLIED. The company logo (owner walkthrough, 13 Nov 2026: "P1 defect, not working at all").
-- Records itself in supabase_migrations.schema_migrations as 20261113110000 (name organization_logo_setter). Apply BEFORE the app deploy that calls it.
--
-- WHY THE LOGO NEVER SAVED (found 13 Nov 2026 from the live definitions):
--   The screens wrote the logo with a plain UPDATE of admin.organization. Policy organization_update checks WITH CHECK
--   admin.fn_can_update_organization(organization_id, parent_organization_id), and that function, for anyone who is not a confirmed
--   platform administrator, ALSO requires access and ORGANIZATIONS UPDATE on the row's PARENT -- even when the parent is not changing.
--   A tenant's own organization (Zappos (Test), 221) sits directly under the platform provider, so an organization admin of the tenant
--   would need ORGANIZATIONS UPDATE in the PROVIDER organization, which they never have. The storage policy "org editor manages own
--   organization logo" let the image in; the record update was refused; the screen said "the company record could not be updated".
--
-- WHAT IT ADDS (nothing else changes: no policy, no grant on a table, no trigger, and fn_can_update_organization is untouched)
--   admin.fn_set_organization_logo(p_organization_id bigint, p_logo_path text) -> jsonb {organization_id, logo_path, logo_updated_at}
--     Sets ONLY logo_path and logo_updated_at (now(), or null when the logo is removed) on one organization.
--     Who may: a confirmed platform administrator, or a caller with access to that organization AND ORGANIZATIONS UPDATE in it --
--     exactly the test the storage policy applies to the file, so whoever may upload the file may record it, and nobody else.
--     The path must be that organization's own folder in the organization-logos bucket ("<organization_id>/<file>", one level) and the
--     file must already be there. p_logo_path null removes the logo from the record.
--     Status and parent never change here, so trg_protect_organization_hierarchy and the root invariant are not engaged.
--
-- Errors: 28000 (no usable session, or a password change required), 42501 (no access or no ORGANIZATIONS UPDATE in that organization),
-- P0002 (no such organization), 23514 (path outside the organization's folder, or no such file).

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261113110000') then
    raise exception 'ORG_LOGO_SETTER_DRIFT: ledger row 20261113110000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if to_regclass('admin.organization') is null or to_regclass('storage.objects') is null then
    raise exception 'ORG_LOGO_SETTER_DRIFT: admin.organization or storage.objects is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'organization' and column_name = 'logo_path')
     or not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'organization' and column_name = 'logo_updated_at') then
    raise exception 'ORG_LOGO_SETTER_DRIFT: admin.organization has no logo_path / logo_updated_at. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_access_organization(bigint)') is null or to_regprocedure('admin.fn_is_confirmed_administrator()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception 'ORG_LOGO_SETTER_DRIFT: an admin helper is missing. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_set_organization_logo(bigint,text)') is not null then
    raise exception 'ORG_LOGO_SETTER_DRIFT: admin.fn_set_organization_logo already exists. Nothing was changed.';
  end if;
end $preflight$;

create function admin.fn_set_organization_logo(p_organization_id bigint, p_logo_path text) returns jsonb
language plpgsql security definer set search_path to 'admin', 'pg_temp' as $f$
declare
  v_path text := nullif(btrim(coalesce(p_logo_path, '')), '');
  v_at timestamptz;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if p_organization_id is null or not exists (select 1 from admin.organization o where o.organization_id = p_organization_id) then
    raise exception 'That organization does not exist.' using errcode = 'P0002';
  end if;
  if not admin.fn_is_confirmed_administrator()
     and not (admin.fn_can_access_organization(p_organization_id)
              and admin.fn_has_interface_privilege_in_org(p_organization_id, array['ORGANIZATIONS'], 'UPDATE')) then
    raise exception 'You do not have permission to change this organization''s logo.' using errcode = '42501';
  end if;

  if v_path is not null then
    -- Only this organization's own folder, one level deep: the same folder the storage policy lets the caller write.
    if split_part(v_path, '/', 1) <> p_organization_id::text or array_length(string_to_array(v_path, '/'), 1) <> 2 or split_part(v_path, '/', 2) = '' then
      raise exception 'The logo must be a file in this organization''s own folder (%/...).', p_organization_id using errcode = '23514';
    end if;
    if not exists (select 1 from storage.objects so where so.bucket_id = 'organization-logos' and so.name = v_path) then
      raise exception 'The logo file was not found. Upload it again.' using errcode = '23514';
    end if;
    v_at := now();
  end if;

  update admin.organization set logo_path = v_path, logo_updated_at = v_at where organization_id = p_organization_id;

  return jsonb_build_object('organization_id', p_organization_id, 'logo_path', v_path, 'logo_updated_at', v_at);
end
$f$;

revoke all on function admin.fn_set_organization_logo(bigint, text) from public, anon;
grant execute on function admin.fn_set_organization_logo(bigint, text) to authenticated;

do $postcheck$
declare v_f regprocedure := to_regprocedure('admin.fn_set_organization_logo(bigint,text)');
begin
  if v_f is null then raise exception 'ORG_LOGO_SETTER_POSTCHECK: the function was not created. Rolling back.'; end if;
  if not (select prosecdef from pg_proc where oid = v_f)
     or has_function_privilege('anon', v_f, 'execute') or has_function_privilege('public', v_f, 'execute')
     or not has_function_privilege('authenticated', v_f, 'execute') then
    raise exception 'ORG_LOGO_SETTER_POSTCHECK: security definer or execute grants are wrong. Rolling back.';
  end if;
  if not exists (select 1 from pg_proc where oid = v_f and proconfig @> array['search_path=admin, pg_temp']) then
    raise exception 'ORG_LOGO_SETTER_POSTCHECK: search_path is not pinned. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261113110000', 'organization_logo_setter');

commit;
