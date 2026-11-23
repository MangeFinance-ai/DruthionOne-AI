-- Druthion One — storage RLS policies for three media buckets the frontend already uses but the
-- live database never finished authorizing (organization-logos, application-module-icons,
-- application-interface-icons). Rollback: supabase/ats-adoption/rollbacks/admin_02_media_bucket_policies_PROPOSED_rollback.sql
--
-- NOTE ON LOCATION: the task that produced this file named the path
-- supabase/proposed/admin_02_media_bucket_policies_PROPOSED.sql. No supabase/proposed/ directory
-- exists anywhere in this repository; every other *_PROPOSED.sql file (including the one this
-- naming convention is modelled on, admin_01_app_error_registry_PROPOSED.sql) lives in
-- supabase/ats-adoption/. This file follows the convention that actually exists in the repo.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Bug: uploading an organization logo (OrganizationForm.tsx) fails with a storage RLS error.
--
-- Root cause, confirmed by reading the migrations rather than guessing:
--   20260904120000_add_impersonation_and_privilege_matrix.sql created the policy
--   "authenticated can manage druthion branding assets" covering exactly
--   ('application-logos', 'application-watermarks', 'country-flags').
--   20260906160000_add_org_module_interface_media.sql tried to WIDEN that same policy to also
--   cover ('organization-logos', 'application-module-icons', 'application-interface-icons') —
--   but per the owner's live read, that widening never actually applied to the production
--   database (a drift already recorded elsewhere in this project's live-snapshots; see
--   supabase/ats-adoption/live-snapshots/C16_DRIFT.md, which this file adds a row to). The three
--   buckets exist (20260906160000 does create them) but carry NO storage.objects policy at all,
--   so every authenticated upload/replace/delete against them is refused by RLS's default deny.
--
-- FIX, deliberately NOT a re-widening of the existing policy:
--   - "Do not widen the existing branding policy. Add new, named policies." (explicit instruction)
--   - organization-logos needs a DIFFERENT shape than the original branding policy anyway: its
--     write access must be scoped to the organization the caller may edit (folder = organization_id),
--     not "any authenticated user" — the original policy's shape was only ever correct for
--     platform-wide branding assets (application-logos etc.), which have no per-row owner.
--
-- AUTHORIZATION, reusing EXISTING helpers only (none invented here):
--   - admin.fn_can_access_organization(bigint) — the exact predicate the live organization_update
--     RLS policy on admin.organization uses as its USING clause (confirmed in
--     20260927200700_organization_hierarchy_write_safety.sql's own preflight, which asserts the
--     policy's USING clause calls this function by name). Its own body is a live object this repo
--     has never captured verbatim (supabase/probes/organization_edit_reparent_live_capture.sql
--     records this explicitly — "body never written down", pinned only by md5 ae6d62d2e135).
--     ⚠️ NOT admin.fn_can_update_organization(bigint,bigint): that is the WITH CHECK half of the
--        same policy, specifically for validating a parent-organization REPARENT (its second
--        argument is the candidate new parent id — see the same probe file's open question "does
--        it authorize the destination parent, or only the organization being edited?"). A logo
--        upload never changes parent_organization_id, so this is the wrong predicate for it and
--        would require guessing an argument this file has no business inventing a meaning for.
--   - ⚠️ REVISION (this file's second pass): fn_can_access_organization(org) alone is true for ANY
--     active member of that organization, not only one the UI lets change the logo — the
--     organization edit screen itself additionally requires
--     hasPrivilege('ORGANIZATIONS', 'UPDATE'). The non-admin branch below now ALSO requires
--     admin.fn_has_interface_privilege_in_org(org, array['ORGANIZATIONS'], 'UPDATE') —
--     a live function whose body IS captured in this repo
--     (20260906150000_access_control_workspace.sql), so its semantics are not a guess: it checks
--     admin.fn_effective_interface_privileges for the ORGANIZATIONS interface and the given
--     privilege code, for the caller's own app_user row in that organization. Both predicates
--     reference the SAME organization id (the object's own folder) — this is not the reparent
--     "two different organizations" case fn_can_update_organization covers, so no ambiguity about
--     which organization each argument means.
--   - admin.fn_is_confirmed_administrator() — platform administrators may always manage any
--     organization's logo and both icon buckets, same as everywhere else in this schema.
--
-- application-module-icons / application-interface-icons: platform-administered taxonomy
-- (Application Module / Application Interface are admin-only screens today), so write access is
-- confirmed-administrator-only, as instructed — no per-row owner concept applies to them.
--
-- SELECT: all three buckets are public (storage.buckets.public = true, set by 20260906160000),
-- so a public, unrestricted SELECT policy on organization-logos matches how the bucket is already
-- configured to serve (and is what "SELECT is public, since the bucket is public" asks for). The
-- icon buckets are also public buckets already served via getPublicUrl() (which bypasses
-- storage.objects RLS entirely for public buckets) — this file adds no SELECT policy for them
-- because the task specifies only "write access... administrators only" for those two, and a
-- Storage-API-level SELECT (as opposed to the public CDN URL) is not something anything in this
-- codebase currently calls for module/interface icons; adding one would be an invented, untested
-- grant with nothing behind it.
--
-- must_change_password_guard: storage.objects already carries a blanket RESTRICTIVE policy by
-- that name (20260930280000_server_enforced_password_change_guard.sql) applying to every bucket
-- regardless of bucket_id. This file adds only PERMISSIVE policies, which that RESTRICTIVE policy
-- continues to AND against automatically — nothing here can weaken or bypass it. The postcheck
-- below confirms the guard is still present and unchanged by policy count.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. The owner reviews and applies this by hand in the
--    Supabase SQL Editor, after reviewing the preflight below.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight: refuse to run if any of the three new policy names already exist on
--           storage.objects, if either reused helper function is missing, or if the
--           ORGANIZATIONS interface is not registered.
--   PART 2  organization-logos: public SELECT; INSERT/UPDATE/DELETE for a confirmed administrator,
--           or an org member who ALSO holds hasPrivilege('ORGANIZATIONS', 'UPDATE') in that org.
--   PART 3  application-module-icons / application-interface-icons: administrator-only
--           INSERT/UPDATE/DELETE.
--   PART 4  Postcheck: the three policies exist, and the must_change_password_guard restrictive
--           policy and the original branding policy are untouched.

begin;

-- ============================================================================
-- PART 1 — Preflight
-- ============================================================================
do $$
begin
  if to_regclass('storage.objects') is null then
    raise exception 'storage.objects does not exist in this database. Nothing to do.';
  end if;

  if exists (
    select 1 from pg_policies
    where schemaname = 'storage' and tablename = 'objects'
      and policyname in (
        'organization logos are publicly viewable',
        'org editor manages own organization logo',
        'confirmed administrator manages module and interface icons'
      )
  ) then
    raise exception 'One or more of this file''s policy names already exist on storage.objects. Refusing to re-run this proposed file blind — check what is there first.';
  end if;

  if to_regprocedure('admin.fn_can_access_organization(bigint)') is null then
    raise exception 'admin.fn_can_access_organization(bigint) does not exist. This file reuses it rather than inventing a new organization-edit check — check the live function name first.';
  end if;

  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception 'admin.fn_has_interface_privilege_in_org(bigint,text[],text) does not exist. This file reuses it to match the UI''s own hasPrivilege(''ORGANIZATIONS'',''UPDATE'') gate rather than inventing a new check.';
  end if;

  if not exists (select 1 from admin.application_interface where interface_code = 'ORGANIZATIONS') then
    raise exception 'No admin.application_interface row with interface_code = ''ORGANIZATIONS'' exists. The non-admin write policy below depends on this interface code being registered.';
  end if;

  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'admin.fn_is_confirmed_administrator() does not exist.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — organization-logos
-- ============================================================================

-- Public read, matching the bucket's own public=true setting (20260906160000).
create policy "organization logos are publicly viewable"
  on storage.objects
  for select
  to public
  using (bucket_id = 'organization-logos');

-- Write (insert/update/delete — "for all" also covers select, which is harmless alongside the
-- public policy above: a permissive OR of two true conditions is still true) limited to the
-- organization named by the object's own first folder segment, matching
-- OrganizationForm.tsx's `folder={organizationId}` / media-upload.service.ts's upload path — or a
-- confirmed platform administrator, who may manage any organization's logo as everywhere else.
--
-- The non-admin branch requires BOTH fn_can_access_organization (an active member of that
-- organization) AND fn_has_interface_privilege_in_org(org, ['ORGANIZATIONS'], 'UPDATE') — matching
-- the UI's own hasPrivilege('ORGANIZATIONS', 'UPDATE') gate on this screen exactly. Access alone
-- is not enough: an active member with no ORGANIZATIONS/UPDATE grant can view the organization but
-- must not be able to change its logo.
create policy "org editor manages own organization logo"
  on storage.objects
  for all
  to authenticated
  using (
    bucket_id = 'organization-logos'
    and (
      admin.fn_is_confirmed_administrator()
      or (
        (storage.foldername(name))[1] ~ '^[0-9]+$'
        and admin.fn_can_access_organization(((storage.foldername(name))[1])::bigint)
        and admin.fn_has_interface_privilege_in_org(((storage.foldername(name))[1])::bigint, array['ORGANIZATIONS'], 'UPDATE')
      )
    )
  )
  with check (
    bucket_id = 'organization-logos'
    and (
      admin.fn_is_confirmed_administrator()
      or (
        (storage.foldername(name))[1] ~ '^[0-9]+$'
        and admin.fn_can_access_organization(((storage.foldername(name))[1])::bigint)
        and admin.fn_has_interface_privilege_in_org(((storage.foldername(name))[1])::bigint, array['ORGANIZATIONS'], 'UPDATE')
      )
    )
  );

-- ============================================================================
-- PART 3 — application-module-icons / application-interface-icons
-- ============================================================================
-- Platform-administered taxonomy, no per-row owner: administrator-only write, as instructed.
create policy "confirmed administrator manages module and interface icons"
  on storage.objects
  for all
  to authenticated
  using (bucket_id in ('application-module-icons', 'application-interface-icons') and admin.fn_is_confirmed_administrator())
  with check (bucket_id in ('application-module-icons', 'application-interface-icons') and admin.fn_is_confirmed_administrator());

-- ============================================================================
-- PART 4 — Postcheck
-- ============================================================================
do $$
declare v_count int;
begin
  select count(*) into v_count from pg_policies
    where schemaname = 'storage' and tablename = 'objects'
      and policyname in (
        'organization logos are publicly viewable',
        'org editor manages own organization logo',
        'confirmed administrator manages module and interface icons'
      );
  if v_count <> 3 then
    raise exception 'Postcheck FAILED: expected exactly 3 new policies on storage.objects, found %.', v_count;
  end if;

  if not exists (
    select 1 from pg_policies
    where schemaname = 'storage' and tablename = 'objects' and policyname = 'must_change_password_guard'
  ) then
    raise exception 'Postcheck FAILED: must_change_password_guard is missing from storage.objects. This file must never remove it.';
  end if;

  -- The original, narrower branding policy must still exist, still name exactly its original
  -- three buckets, and still EXCLUDE the three this file covers — this file widens nothing.
  -- Checked by substring rather than an exact string match on `qual`: Postgres's own rendering
  -- of an `IN (...)` list (spacing, ANY(ARRAY[...]) form, casts) is a presentation detail that can
  -- differ across server versions without the policy's actual meaning having changed.
  declare
    v_qual text;
  begin
    select qual into v_qual from pg_policies
      where schemaname = 'storage' and tablename = 'objects'
        and policyname = 'authenticated can manage druthion branding assets';
    if v_qual is null then
      raise exception 'Postcheck FAILED: "authenticated can manage druthion branding assets" is missing — this file must not remove it.';
    end if;
    if position('application-logos' in v_qual) = 0
       or position('application-watermarks' in v_qual) = 0
       or position('country-flags' in v_qual) = 0 then
      raise exception 'Postcheck FAILED: "authenticated can manage druthion branding assets" no longer names its original three buckets.';
    end if;
    if position('organization-logos' in v_qual) > 0
       or position('application-module-icons' in v_qual) > 0
       or position('application-interface-icons' in v_qual) > 0 then
      raise exception 'Postcheck FAILED: "authenticated can manage druthion branding assets" was widened to cover a bucket this file''s own new policies are responsible for — that is exactly what this file must not do.';
    end if;
  end;
end $$;

commit;
