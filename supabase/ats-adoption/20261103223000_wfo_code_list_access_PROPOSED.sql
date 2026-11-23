-- 20261103223000 — WFO HR Settings → Code Lists can manage the organization's code values.
--
-- admin.code_list (global list definitions) and admin.code_value (per-organization values) are shared platform tables.
-- Today only MFIN's Code Lists interface (MFIN_ADM_CODELIST) may read or change values, so WFO's Code Lists screen
-- (WFO_CFG_CODELIST) shows nothing to an HR administrator without MFIN rights.
--
-- Fix: four ADDITIONAL permissive policies on admin.code_value for WFO_CFG_CODELIST READ / CREATE / UPDATE / DELETE,
-- limited to the caller's own organization's rows (never global rows, organization_id is null). The MFIN policies and
-- the restrictive mfin_active_organization_only policy are not touched, so MFIN access is exactly as before and every
-- WFO write is still confined to the active organization. admin.code_list stays read-only (no new lists).
-- Rollback: rollbacks/20261103223000_..._rollback.sql drops the four policies.

begin;

do $pre$
begin
  if to_regclass('admin.code_list') is null or to_regclass('admin.code_value') is null then
    raise exception 'admin.code_list / admin.code_value not found. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_CODELIST') then
    raise exception 'WFO_CFG_CODELIST interface not found. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'admin' and tablename = 'code_value'
                   and policyname = 'mfin_active_organization_only' and permissive = 'RESTRICTIVE') then
    raise exception 'The restrictive active-organization policy on admin.code_value is missing. Nothing was changed.';
  end if;
end $pre$;

drop policy if exists wfo_code_value_select on admin.code_value;
create policy wfo_code_value_select on admin.code_value for select to authenticated
  using (organization_id is not null and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_CODELIST'], 'READ'));

drop policy if exists wfo_code_value_insert on admin.code_value;
create policy wfo_code_value_insert on admin.code_value for insert to authenticated
  with check (organization_id is not null and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_CODELIST'], 'CREATE'));

drop policy if exists wfo_code_value_update on admin.code_value;
create policy wfo_code_value_update on admin.code_value for update to authenticated
  using (organization_id is not null and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_CODELIST'], 'UPDATE'))
  with check (organization_id is not null and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_CODELIST'], 'UPDATE'));

drop policy if exists wfo_code_value_delete on admin.code_value;
create policy wfo_code_value_delete on admin.code_value for delete to authenticated
  using (organization_id is not null and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_CODELIST'], 'DELETE'));

do $post$
begin
  if (select count(*) from pg_policies where schemaname = 'admin' and tablename = 'code_value' and policyname like 'wfo\_code\_value\_%') <> 4 then
    raise exception 'Postcheck failed: expected four wfo_code_value_* policies.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'admin' and tablename = 'code_value' and 'anon' = any (roles)) then
    raise exception 'Postcheck failed: a code value policy applies to anon.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;
