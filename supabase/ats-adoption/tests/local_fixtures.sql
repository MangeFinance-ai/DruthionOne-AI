-- LOCAL ONLY. Org, people, legal entity and the existing CLASSIC invoice template, as the live data looks (brief section 3 and 6).
insert into admin.organization values (178, 'DTSLLC', 'DTS LLC', 'USD', true), (181, 'DTSPVTLTD', 'DTS PVT LTD', 'INR', true), (999, 'OTHER', 'Other Org', 'USD', true);
insert into wfo.wfo_employee (employee_id, organization_id, first_name, last_name, employee_number, auth_user_id) values
  ('e0692de4-effe-4397-bbea-c5d3bfe9fe3a', 181, 'Udaya', 'Dwibhasyam', 'EMP-000003', '00000000-0000-0000-0000-0000000000d1'),
  ('6d12dc05-7295-43fa-85e5-f20f5afa51e8', 181, 'Poorna', 'Chodavarapu', 'EMP-000006', '00000000-0000-0000-0000-0000000000d2');
insert into wfo.wfo_employee (organization_id, first_name, last_name, employee_number)
  select 181, 'Other', 'Person' || g, 'EMP-1' || lpad(g::text, 5, '0') from generate_series(1, 9) g;
insert into wfo.wfo_employee (organization_id, first_name, last_name, employee_number, auth_user_id) values (999, 'Outsider', 'Employee', 'EMP-999', '00000000-0000-0000-0000-0000000000c1');
insert into mfin.legal_entity values ('637b7c29-c58e-4e46-b433-46f1be77ba14', 181, 'DTS PVT LTD', 1);
insert into mfin.invoice_template (id, organization_id, legal_entity_id, template_code, template_name, layout_code, issuer_display_name, is_default)
  values ('02a60aa9-ad62-4037-a562-02378a46340d', 181, '637b7c29-c58e-4e46-b433-46f1be77ba14', 'CLASSIC', 'Classic', 'CLASSIC', 'DTS PVT LTD', true);
