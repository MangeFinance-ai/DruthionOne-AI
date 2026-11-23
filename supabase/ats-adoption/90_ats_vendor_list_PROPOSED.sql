-- Druthion ATS vendor list (schema `ats`). APPLIED live 2026-11-16 (project ftvphmlllttgtpmmgzvp); file name keeps _PROPOSED so the harness paths stay stable. Follows 79_ats_write_paths_PROPOSED.sql.
-- 73-79 are never edited. This file adds ONE read-only function and nothing else: no table, no policy, no grant on
-- mfin.vendor, no audit CHECK change.
--
-- Why: ATS screens (opening, submission, vendor pages) need to show and pick a vendor by name. mfin.vendor's own
-- select policy needs the MFIN interface MFIN_MO_VENDOR READ, which an ATS-only recruiter does not hold, and the
-- table also carries tax and bank columns an ATS user must never see. So instead of widening anything on
-- mfin.vendor, this function hands out exactly three columns.
--
--   ats.fn_list_vendors() returns jsonb  -- array of {"id", "vendor_code", "vendor_name"}, ordered by vendor_name, id
--     gate: ats.fn_can(array['ATS_VENDOR','ATS_SUBMISSION','ATS_OPENING'], 'READ')  (any one of the three)
--     rows: mfin.vendor where organization_id = the caller's active organization. An empty list is '[]', never null.
--
-- Same pattern as 79: security definer, set search_path = ats, pg_temp, owner postgres, EXECUTE to authenticated only.
-- Guard order (79's ats.fn_guard_79, reused): must-change-password (42501, hint must_change_password)
--   -> organization (42501) -> auth.uid() (42501) -> fn_can (42501). Read-only: no lock, no audit row.
-- Security definer bypasses RLS, so tenancy is enforced here by the organization_id filter.
--
-- OWNER DECISIONS FLAGGED (see the report):
--   * ALL vendors of the organization are returned, whatever mfin.vendor.status says (the owner did not ask for an
--     ACTIVE-only list, and status itself is not returned). An inactive vendor is therefore listed and cannot be
--     told apart from an active one.
--   * This deliberately shows vendor id/code/name to ATS users who do NOT hold MFIN_MO_VENDOR READ.
-- The VERIFY proves the body names no mfin.vendor column other than id, organization_id, vendor_code, vendor_name.
-- Rollback (rollbacks/90_...): drops the function. Idempotent both ways.

begin;

-- 0 preflight --------------------------------------------------------------------------------------------
do $pre$
declare v_missing text;
begin
  if to_regprocedure('ats.fn_guard_79(text[],text)') is null then
    raise exception 'ATS90_PRECONDITION: ats.fn_guard_79(text[],text) (79) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regclass('mfin.vendor') is null then
    raise exception 'ATS90_PRECONDITION: mfin.vendor is missing. Nothing was changed.' using errcode = '55000';
  end if;
  select string_agg(c, ', ') into v_missing
    from unnest(array['id','organization_id','vendor_code','vendor_name']) c
   where not exists (select 1 from pg_catalog.pg_attribute a
                      where a.attrelid = 'mfin.vendor'::regclass and a.attname = c and a.attnum > 0 and not a.attisdropped);
  if v_missing is not null then
    raise exception 'ATS90_PRECONDITION: mfin.vendor has no column(s) %. Nothing was changed.', v_missing using errcode = '55000';
  end if;
end $pre$;

-- 1 fn_list_vendors --------------------------------------------------------------------------------------
-- Keep this body free of any other mfin.vendor column name, of `*` and of whole-row conversions: the VERIFY refuses them.
create or replace function ats.fn_list_vendors()
returns jsonb language plpgsql stable security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_VENDOR','ATS_SUBMISSION','ATS_OPENING'], 'READ');
begin
  return coalesce(
    (select jsonb_agg(jsonb_build_object('id', v.id, 'vendor_code', v.vendor_code, 'vendor_name', v.vendor_name)
                      order by v.vendor_name, v.id)
       from mfin.vendor v
      where v.organization_id = v_org),
    '[]'::jsonb);
end $$;

alter function ats.fn_list_vendors() owner to postgres;
revoke all on function ats.fn_list_vendors() from public, anon;
grant execute on function ats.fn_list_vendors() to authenticated;

commit;
