begin;

drop policy if exists mfin_customer_select on mfin.customer;
drop policy if exists mfin_customer_insert on mfin.customer;
drop policy if exists mfin_customer_update on mfin.customer;
drop policy if exists mfin_customer_delete on mfin.customer;
drop policy if exists mfin_vendor_select on mfin.vendor;
drop policy if exists mfin_vendor_insert on mfin.vendor;
drop policy if exists mfin_vendor_update on mfin.vendor;
drop policy if exists mfin_vendor_delete on mfin.vendor;

delete from admin.user_role assignment
using admin.application_interface interface,
      admin.application app
where assignment.interface_id = interface.interface_id
  and interface.application_id = app.application_id
  and app.application_code = 'MFIN'
  and interface.interface_code in ('CUSTOMERS', 'VENDORS');

delete from admin.role_interface_privilege grant_row
using admin.application_interface interface,
      admin.application app
where grant_row.interface_id = interface.interface_id
  and interface.application_id = app.application_id
  and app.application_code = 'MFIN'
  and interface.interface_code in ('CUSTOMERS', 'VENDORS');

delete from admin.application_interface interface
using admin.application app
where interface.application_id = app.application_id
  and app.application_code = 'MFIN'
  and interface.interface_code in ('CUSTOMERS', 'VENDORS');

commit;
notify pgrst, 'reload schema';
