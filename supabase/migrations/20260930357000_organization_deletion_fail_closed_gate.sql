-- Druthion One -- a fail-closed gate in front of the existing organization deletion cascade, plus
-- an extended impact preview. Additive only: admin.fn_preview_organization_deletion and
-- admin.fn_delete_organization_cascade are NOT modified -- both are reused exactly as they are.
--
-- ⚠️ NOT APPLIED, AND NOT INTENDED TO BE CALLED FROM ANY UI IN THIS PASS. Written, reviewed and
--    syntax-checked only. No frontend wiring is added -- this story implements the operation, it
--    does not offer a button for it.
--
-- ============================================================================================
-- THE GAP THIS CLOSES
-- ============================================================================================
-- admin.fn_delete_organization_cascade (20260930210000) is a real, working, carefully-ordered
-- permanent-purge primitive -- correctly root-context-gated, correctly transactional, correctly
-- writes a permanent admin.organization_deletion_manifest row. But it has NO precondition on HOW
-- MUCH it is about to delete: it deletes every mfin.ap_invoice / ar_invoice / payment / receipt /
-- journal_entry row in the subtree, and every app_audit.event / access_change_audit /
-- impersonation_audit row, unconditionally, whether the target is an empty organization created
-- five minutes ago for a test or a tenant with a year of real financial history. That is exactly
-- right for "reserve physical purge for empty/test organizations after dependency validation" --
-- and exactly wrong for anything else, with nothing today that tells the two apart before the
-- DELETE statements run. This migration adds that precondition in front of the existing function,
-- without changing one line inside it.
--
-- admin.fn_preview_organization_deletion also does not report two categories this task's impact
-- preview requires: organization memberships (admin.user_organization) and role ASSIGNMENTS
-- (admin.user_role, as opposed to organization-owned role DEFINITIONS, which it already counts).
-- admin.fn_organization_deletion_impact below reuses fn_preview_organization_deletion for
-- everything it already computes and adds only those two, plus a WFO/MFIN business-data row count
-- and the safe/blocked verdict itself.
--
-- ============================================================================================
-- THE FIX
-- ============================================================================================
--   admin.fn_organization_deletion_impact(organization_id)   read-only. Everything
--     fn_preview_organization_deletion already returns, PLUS membership_count, role_assignment_count,
--     business_data_row_count (WFO leave/timesheet + MFIN invoice/payment/receipt/journal rows across
--     the subtree), has_child_organizations, and safe_to_cascade_delete (true only when there are no
--     child organizations AND business_data_row_count = 0).
--
--   admin.fn_request_organization_deletion(organization_id, confirmation, reason,
--     force_cascade_with_business_data default false)   the gate. Refuses (fails closed) when
--     safe_to_cascade_delete is false UNLESS force_cascade_with_business_data is explicitly true --
--     "an explicitly supported cascade mode", never a default. When refused, the exception names
--     admin.fn_set_organization_status as the recommended path for production data ("prefer
--     deactivation"). When permitted, delegates the ENTIRE deletion to the existing, unmodified
--     admin.fn_delete_organization_cascade -- this function adds a gate, not a second
--     implementation of the cascade itself.
--
-- Reversible: supabase/rollbacks/20260930357000_organization_deletion_fail_closed_gate_rollback.sql

begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_preview_organization_deletion(bigint)') is null
     or to_regprocedure('admin.fn_delete_organization_cascade(bigint,text,text)') is null
     or to_regprocedure('admin.fn_set_organization_status(bigint,boolean,text)') is null then
    raise exception '20260930357000 requires the existing organization deletion/status primitives (20260930210000). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator_at_provider_root()') is null then
    raise exception '20260930357000 requires 20260930355000. Nothing was changed.';
  end if;
end $preflight$;

-- ============================================================================================
-- PART 1 -- the extended, read-only impact preview.
-- ============================================================================================
create or replace function admin.fn_organization_deletion_impact(p_organization_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_base jsonb;
  v_org_ids bigint[];
  v_membership_count integer;
  v_role_assignment_count integer;
  v_business_rows integer;
  v_has_children boolean;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may preview an organization deletion.' using errcode = '42501';
  end if;

  -- Reused, not re-derived: the existing preview already validates the organization exists, is
  -- not the provider, and computes descendant/app_user/employee/role/application/location counts.
  v_base := admin.fn_preview_organization_deletion(p_organization_id);

  with recursive subtree as (
    select organization_id from admin.organization where organization_id = p_organization_id
    union all
    select o.organization_id from subtree s join admin.organization o on o.parent_organization_id = s.organization_id
  )
  select array_agg(organization_id) into v_org_ids from subtree;

  select count(*) into v_membership_count from admin.user_organization where organization_id = any(v_org_ids);
  select count(*) into v_role_assignment_count from admin.user_role where organization_id = any(v_org_ids);

  select
    coalesce((select count(*) from wfo.wfo_timesheet where organization_id = any(v_org_ids)), 0)
    + coalesce((select count(*) from wfo.wfo_leave_request where organization_id = any(v_org_ids)), 0)
    + coalesce((select count(*) from mfin.ap_invoice where organization_id = any(v_org_ids)), 0)
    + coalesce((select count(*) from mfin.ar_invoice where organization_id = any(v_org_ids)), 0)
    + coalesce((select count(*) from mfin.payment where organization_id = any(v_org_ids)), 0)
    + coalesce((select count(*) from mfin.receipt where organization_id = any(v_org_ids)), 0)
    + coalesce((select count(*) from mfin.journal_entry where organization_id = any(v_org_ids)), 0)
  into v_business_rows;

  v_has_children := coalesce((v_base ->> 'descendant_count')::integer, 0) > 0;

  return v_base || jsonb_build_object(
    'membership_count', v_membership_count,
    'role_assignment_count', v_role_assignment_count,
    'business_data_row_count', v_business_rows,
    'has_child_organizations', v_has_children,
    'safe_to_cascade_delete', (not v_has_children) and v_business_rows = 0
  );
end;
$function$;

comment on function admin.fn_organization_deletion_impact(bigint) is
  '20260930357000: extends admin.fn_preview_organization_deletion (reused, unmodified) with membership_count, role_assignment_count, business_data_row_count and the safe_to_cascade_delete verdict admin.fn_request_organization_deletion enforces.';

revoke all on function admin.fn_organization_deletion_impact(bigint) from public, anon, service_role;
grant execute on function admin.fn_organization_deletion_impact(bigint) to authenticated;

-- ============================================================================================
-- PART 2 -- the fail-closed gate in front of the existing cascade.
-- ============================================================================================
create or replace function admin.fn_request_organization_deletion(
  p_organization_id bigint,
  p_confirmation text,
  p_reason text,
  p_force_cascade_with_business_data boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_impact jsonb;
begin
  -- ⚠️ PROVIDER-ROOT CONTEXT, NOT MERELY CONFIRMED ADMINISTRATOR. fn_delete_organization_cascade
  --    already enforces this internally; checked again here so the refusal happens before the
  --    (expensive, and for a real org, destructive) impact computation even runs.
  if not admin.fn_is_confirmed_administrator_at_provider_root() then
    raise exception 'Only a confirmed System Administrator operating at Druthion Platform Operations may request an organization deletion.' using errcode = '42501';
  end if;

  if admin.fn_provider_organization_id() = p_organization_id then
    raise exception 'Druthion Platform Operations cannot be deleted.';
  end if;

  v_impact := admin.fn_organization_deletion_impact(p_organization_id);

  -- ⚠️ FAIL CLOSED. An explicit, separate boolean is the "explicitly supported cascade mode" this
  --    task requires -- never a default, never inferred from the confirmation string alone.
  if not (v_impact ->> 'safe_to_cascade_delete')::boolean and not p_force_cascade_with_business_data then
    raise exception
      'Organization % has % child organization(s) and % business/transactional row(s). Permanent deletion is refused by default. Use admin.fn_set_organization_status to deactivate it instead, or pass force_cascade_with_business_data = true to explicitly override (this permanently destroys financial, timesheet and audit history in the subtree).',
      p_organization_id, (v_impact ->> 'descendant_count'), (v_impact ->> 'business_data_row_count')
      using errcode = '23503';
  end if;

  -- Delegates entirely to the existing, unmodified cascade -- this function is a gate, not a
  -- second implementation.
  return admin.fn_delete_organization_cascade(p_organization_id, p_confirmation, p_reason)
    || jsonb_build_object('impact_at_request_time', v_impact, 'forced', p_force_cascade_with_business_data);
end;
$function$;

comment on function admin.fn_request_organization_deletion(bigint, text, text, boolean) is
  '20260930357000: fails closed when the target has child organizations or any WFO/MFIN business-data row, unless force_cascade_with_business_data is explicitly true. Requires provider-root context. Delegates the actual deletion to the existing, unmodified admin.fn_delete_organization_cascade. Not wired into any UI in this pass.';

revoke all on function admin.fn_request_organization_deletion(bigint, text, text, boolean) from public, anon, service_role;
grant execute on function admin.fn_request_organization_deletion(bigint, text, text, boolean) to authenticated;

-- ============================================================================================
-- PART 3 -- postconditions
-- ============================================================================================
do $postcheck$
begin
  if to_regprocedure('admin.fn_organization_deletion_impact(bigint)') is null
     or to_regprocedure('admin.fn_request_organization_deletion(bigint,text,text,boolean)') is null then
    raise exception 'Postcondition failed: both new functions must exist.';
  end if;
  if has_function_privilege('anon', 'admin.fn_request_organization_deletion(bigint,text,text,boolean)', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_request_organization_deletion(bigint,text,text,boolean)', 'EXECUTE') then
    raise exception 'Postcondition failed: an unintended role can execute fn_request_organization_deletion.';
  end if;
  if (select prosrc from pg_proc where oid = to_regprocedure('admin.fn_request_organization_deletion(bigint,text,text,boolean)')) not like '%fn_is_confirmed_administrator_at_provider_root%' then
    raise exception 'Postcondition failed: root-context gate is missing.';
  end if;
  if (select prosrc from pg_proc where oid = to_regprocedure('admin.fn_request_organization_deletion(bigint,text,text,boolean)')) not like '%safe_to_cascade_delete%' then
    raise exception 'Postcondition failed: the fail-closed check is missing.';
  end if;
  -- fn_delete_organization_cascade and fn_preview_organization_deletion must be untouched.
  if to_regprocedure('admin.fn_delete_organization_cascade(bigint,text,text)') is null
     or to_regprocedure('admin.fn_preview_organization_deletion(bigint)') is null then
    raise exception 'Postcondition failed: the existing cascade/preview functions are missing.';
  end if;
  raise notice 'Postconditions passed. Organization deletion now fails closed on business data or child organizations by default.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';
