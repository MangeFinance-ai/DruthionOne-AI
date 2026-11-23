-- LOCAL ONLY. Run after file 17 has created PAYROLL_ADMIN. User A and user B = PAYROLL_ADMIN (org 181; two are needed because the approver must differ),
-- B2 = an ORG_ADMIN person WITHOUT payroll (ORG_ADMIN cannot hold payroll grants), user C = ORG_ADMIN in org 999,
-- D1 / D2 = Udaya / Poorna as EMPLOYEE, H = an HR person holding only EMPLOYEE.
insert into admin.user_role (auth_user_id, organization_id, role_id, status)
  select u.uid::uuid, u.org, r.role_id, true from (values
    ('00000000-0000-0000-0000-0000000000a1', 181, 'PAYROLL_ADMIN'), ('00000000-0000-0000-0000-0000000000b1', 181, 'PAYROLL_ADMIN'), ('00000000-0000-0000-0000-0000000000b2', 181, 'ORG_ADMIN'),
    ('00000000-0000-0000-0000-0000000000c1', 999, 'ORG_ADMIN'), ('00000000-0000-0000-0000-0000000000d1', 181, 'EMPLOYEE'),
    ('00000000-0000-0000-0000-0000000000d2', 181, 'EMPLOYEE'), ('00000000-0000-0000-0000-0000000000e1', 181, 'EMPLOYEE'),
    ('00000000-0000-0000-0000-0000000000c1', 999, 'EMPLOYEE')) u(uid, org, code) join admin.role r on r.role_code = u.code;
