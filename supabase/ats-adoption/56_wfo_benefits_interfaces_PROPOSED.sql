-- PROPOSED -- NOT APPLIED. APPLY ONLY AFTER THE APP CODE IS DEPLOYED, otherwise a tab entry appears that the app cannot render.
-- Payroll program, file 56 (interfaces and self-read policies for the employee profile tabs). Records itself in supabase_migrations.schema_migrations as 20261112250000 (name wfo_benefits_interfaces).
-- Apply AFTER files 41, 42, 43, 54, 54a and 54d (54d: the enrollment functions answer 42501 until this file and 56g are applied). Role grants are NOT in this file: they are in 56g_wfo_benefits_grants_REVIEW.sql (not a migration), exactly as files 29 and 30 were split.
--
-- REWRITTEN 11 NOV (owner): the old "Employment & Benefits" container and its five WFO_HR_BEN_* section rows are gone. The HR profile is a tab bar; each tab is one registry row under WFO_HR_EMPLOYEE (interface 70):
--   WFO_HR_EMP_COMPENSATION 40, WFO_HR_EMP_BANK 41, WFO_HR_EMP_TAX 42     already live (they gate the writes too); the new section content is drawn on those tabs, one editor each
--   WFO_HR_EMP_LEAVE        43   NEW  "Leave"                (module 11, parent 70)
--   WFO_HR_EMP_BENEFITS     44   NEW  "Benefits enrollment"  (module 11, parent 70)
-- and My Profile has five READ-ONLY tabs after Resume (WFO_MY_RESUME 50), each under WFO_MY_PROFILE:
--   WFO_MY_COMP 60 "Compensation"   WFO_MY_LEAVE_BAL 70 "Leave"   WFO_MY_BANK 80 "Bank account"   WFO_MY_TAX 90 "Tax profile"   WFO_MY_BENEFITS 100 "Benefits"
-- All seven NEW rows are TAB rows in application 5 (WFO), no route, not navigable, a privilege gate only (the shape of WFO_HR_EMP_BANK in file 29).
-- RELABELS (reversible, saved in wfo.c56_backup): WFO_HR_COMPENSATION becomes "Compensation Dashboard" (same route /wfo/people/compensation, same component key); it is the read-only overview (fn_compensation_dashboard).
-- SELF-READ POLICIES (additive, permissive, select only): a person may read their OWN row in wfo_employee_compensation (needs READ on WFO_MY_COMP), wfo_employee_bank_account (WFO_MY_BANK) and wfo_employee_tax_profile (WFO_MY_TAX).
--   The column grants already limit what the API can return on the bank and tax tables to masked columns (no ciphertext), so "own, masked" holds without a view. No insert, update or delete policy is added.
--
-- Pay writes stay gated on WFO_HR_EMP_COMPENSATION (interface 133); bank and tax writes on WFO_HR_EMP_BANK and WFO_HR_EMP_TAX. The rows added here gate what a person sees and (WFO_HR_EMP_LEAVE, WFO_HR_EMP_BENEFITS) what HR does.
-- Organization admins and WFO admins receive the new rows automatically through the file 24 and 26 triggers; the VERIFY file shows it, and the owner STOPS if it did not happen. Nothing is granted by hand.

begin;

do $preflight$
declare v_code text; v_parent record; v_mine record;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112250000') then
    raise exception 'BENEFITS_IFACE_DRIFT: ledger row 20261112250000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112233000') then
    raise exception 'BENEFITS_IFACE_DRIFT: file 54d (ledger 20261112233000, benefit enrollments) is not applied; apply it first. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112230000') then
    raise exception 'BENEFITS_IFACE_DRIFT: file 54 (ledger 20261112230000) is not applied; apply files 41, 42, 43 and 54 first. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application where application_id = 5 and application_code = 'WFO' and status = true) then
    raise exception 'BENEFITS_IFACE_DRIFT: application_id 5 (WFO) is missing or inactive. Nothing was changed.';
  end if;
  select interface_id, module_id, application_id, status into v_parent from admin.application_interface where interface_code = 'WFO_HR_EMPLOYEE';
  if not found or v_parent.interface_id <> 70 or v_parent.module_id <> 11 or v_parent.application_id <> 5 or v_parent.status is not true then
    raise exception 'BENEFITS_IFACE_DRIFT: parent WFO_HR_EMPLOYEE is not interface 70 in module 11 of application 5 (found %). Nothing was changed.', coalesce(v_parent.interface_id::text, 'none');
  end if;
  select interface_id, module_id, application_id, status into v_mine from admin.application_interface where interface_code = 'WFO_MY_PROFILE';
  if not found or v_mine.application_id <> 5 or v_mine.status is not true then
    raise exception 'BENEFITS_IFACE_DRIFT: WFO_MY_PROFILE is missing, inactive or not in application 5. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_HR_COMPENSATION' and application_id = 5 and status = true and route = '/wfo/people/compensation') then
    raise exception 'BENEFITS_IFACE_DRIFT: WFO_HR_COMPENSATION is missing or has moved. Nothing was changed.';
  end if;
  foreach v_code in array array['WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS'] loop
    if exists (select 1 from admin.application_interface where interface_code = v_code) then
      raise exception 'BENEFITS_IFACE_DRIFT: interface_code % already exists. Nothing was changed.', v_code;
    end if;
  end loop;
  foreach v_code in array array['WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX'] loop
    if not exists (select 1 from admin.application_interface where interface_code = v_code and parent_interface_id = 70 and status = true) then
      raise exception 'BENEFITS_IFACE_DRIFT: tab % is missing under WFO_HR_EMPLOYEE. Nothing was changed.', v_code;
    end if;
  end loop;
  if exists (select 1 from admin.application_interface where application_id = 5 and parent_interface_id = 70 and display_order in (43, 44) and status = true) then
    raise exception 'BENEFITS_IFACE_DRIFT: another tab under Employee already has display_order 43 or 44. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface i join admin.application_interface p on p.interface_id = i.parent_interface_id and p.interface_code = 'WFO_MY_PROFILE'
              where i.status and i.display_order in (60, 70, 80, 90, 100)) then
    raise exception 'BENEFITS_IFACE_DRIFT: another My Profile tab already has display_order 60, 70, 80, 90 or 100. Nothing was changed.';
  end if;
  if to_regclass('wfo.c56_backup') is not null then raise exception 'BENEFITS_IFACE_DRIFT: wfo.c56_backup already exists. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_wfo_is_own_employee(uuid)') is null then raise exception 'BENEFITS_IFACE_DRIFT: wfo.fn_wfo_is_own_employee(uuid) is missing. Nothing was changed.'; end if;
end $preflight$;

create table wfo.c56_backup (interface_code text primary key, interface_name text, interface_description text);
revoke all on table wfo.c56_backup from public, anon, authenticated;
insert into wfo.c56_backup select interface_code, interface_name, interface_description from admin.application_interface where interface_code = 'WFO_HR_COMPENSATION';
update admin.application_interface set interface_name = 'Compensation Dashboard',
  interface_description = 'Read-only overview: who needs pay, bank, tax or leave set up, and recent pay changes. Pay is edited on the employee''s profile, not here.'
 where interface_code = 'WFO_HR_COMPENSATION';

insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, status, interface_type, route, component_key, is_navigable, display_order)
select 5, 11, 70, v.code, v.name, v.descr, true, 'TAB', null, null, false, v.ord
  from (values ('WFO_HR_EMP_LEAVE', 'Leave', 'Leave tab of the employee profile (HR view): which policies apply and the person''s balances. A privilege gate only; no route.', 43),
               ('WFO_HR_EMP_BENEFITS', 'Benefits enrollment', 'Benefits enrollment tab of the employee profile (HR view; file 54d). Edits add a new dated row; nothing is overwritten. A privilege gate only; no route.', 44)) v (code, name, descr, ord);
insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, status, interface_type, route, component_key, is_navigable, display_order)
select 5, m.module_id, m.interface_id, v.code, v.name, v.descr, true, 'TAB', null, null, false, v.ord
  from admin.application_interface m
  cross join (values ('WFO_MY_COMP', 'Compensation', 'My Profile tab: a person''s own pay, read only.', 60),
                     ('WFO_MY_LEAVE_BAL', 'Leave', 'My Profile tab: a person''s own leave balances, read only.', 70),
                     ('WFO_MY_BANK', 'Bank account', 'My Profile tab: a person''s own bank account, masked, read only.', 80),
                     ('WFO_MY_TAX', 'Tax profile', 'My Profile tab: a person''s own tax profile, masked, read only.', 90),
                     ('WFO_MY_BENEFITS', 'Benefits', 'My Profile tab: a person''s own benefit enrollments, read only.', 100)) v (code, name, descr, ord)
 where m.interface_code = 'WFO_MY_PROFILE';  -- all after Resume (50), as the owner asked on 11 Nov

-- Self-read policies (permissive; the existing privilege-keyed select policies stay as they are).
create policy wfo_employee_bank_account_select_own on wfo.wfo_employee_bank_account for select to authenticated
  using (wfo.fn_wfo_is_own_employee(employee_id) and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_BANK'], 'READ'));
create policy wfo_employee_tax_profile_select_own on wfo.wfo_employee_tax_profile for select to authenticated
  using (wfo.fn_wfo_is_own_employee(employee_id) and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_TAX'], 'READ'));
create policy wfo_employee_compensation_select_own on wfo.wfo_employee_compensation for select to authenticated
  using (wfo.fn_wfo_is_own_employee(employee_id) and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_COMP'], 'READ'));

do $postcheck$
begin
  if (select count(*) from admin.application_interface where interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS')
        and application_id = 5 and interface_type = 'TAB' and status and route is null and component_key is null and not is_navigable) <> 7 then
    raise exception 'BENEFITS_IFACE_POSTCHECK: the seven rows are not all active TAB rows with no route. Rolling back.';
  end if;
  if (select count(*) from admin.application_interface where interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS') and parent_interface_id = 70) <> 2 then
    raise exception 'BENEFITS_IFACE_POSTCHECK: the two HR tabs are not children of WFO_HR_EMPLOYEE. Rolling back.';
  end if;
  if (select count(*) from admin.application_interface c join admin.application_interface p on p.interface_id = c.parent_interface_id and p.interface_code = 'WFO_MY_PROFILE'
        where c.interface_code in ('WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS')) <> 5 then
    raise exception 'BENEFITS_IFACE_POSTCHECK: the five My Profile tabs are not children of WFO_MY_PROFILE. Rolling back.';
  end if;
  if (select count(*) from pg_policies where schemaname = 'wfo' and policyname in ('wfo_employee_bank_account_select_own', 'wfo_employee_tax_profile_select_own', 'wfo_employee_compensation_select_own')) <> 3 then
    raise exception 'BENEFITS_IFACE_POSTCHECK: a self-read policy is missing. Rolling back.';
  end if;
  if (select interface_name from admin.application_interface where interface_code = 'WFO_HR_COMPENSATION') <> 'Compensation Dashboard' then
    raise exception 'BENEFITS_IFACE_POSTCHECK: the dashboard relabel did not apply. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112250000', 'wfo_benefits_interfaces');

commit;
