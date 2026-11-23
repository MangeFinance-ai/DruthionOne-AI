-- READ-ONLY. Per go-live organization and MFIN_ADMIN holder: which navigable MFIN screens they have no active MFIN_ADMIN
-- assignment for. Selects only. Run it before mfin_golive_01_admin_screens_PROPOSED.sql (expect the eight screens it adds)
-- and after (expect `missing` empty, or only screens outside its scope).
-- Go-live organizations: 178 DTS LLC, 179 DTS LLC AZ, 180 Amazon, 181 DTS PVT LTD, 220 DTSPrime (not 221, not 224).
--   missing             navigable, active MFIN screens with no ACTIVE MFIN_ADMIN user_role row for this user here
--   in_golive01_scope   the subset go-live 01 adds
--   outside_scope       the rest (go-live 01 does not add these)
--   via_other_role      of the missing, those the user already reaches here through another active role
--   assignable_now      of the in-scope ones, those fn_is_valid_user_role_assignment accepts today
with scope(interface_code) as (values ('MFIN_ACC_BANK_RECON'), ('MFIN_ACC_BANK_STATEMENT'), ('MFIN_ACC_TRANSFER'), ('MFIN_ADM_BANK_ACCOUNT'),
  ('MFIN_ADM_SETUP'), ('MFIN_MI_STATEMENT'), ('MFIN_MO_STATEMENT'), ('MFIN_MI_RECURRING_INVOICE')),
role as (select role_id from admin.role where role_code::text = 'MFIN_ADMIN'),
holders as (select distinct ur.auth_user_id, ur.organization_id from admin.user_role ur, role
            where ur.role_id = role.role_id and ur.status and ur.organization_id in (178, 179, 180, 181, 220)),
screens as (select ai.interface_id, ai.interface_code::text as interface_code, ai.application_id, ai.module_id
            from admin.application_interface ai join admin.application a on a.application_id = ai.application_id
            where a.application_code::text = 'MFIN' and ai.status and ai.is_navigable),
missing as (select h.*, s.*, s.interface_code in (select interface_code from scope) as in_scope,
                   exists (select 1 from admin.user_role o where o.auth_user_id = h.auth_user_id and o.organization_id = h.organization_id
                           and o.interface_id = s.interface_id and o.status) as via_other,
                   admin.fn_is_valid_user_role_assignment(h.auth_user_id, (select role_id from role), h.organization_id, s.application_id, s.module_id, s.interface_id) as assignable
            from holders h cross join screens s
            where not exists (select 1 from admin.user_role ur, role where ur.auth_user_id = h.auth_user_id and ur.organization_id = h.organization_id
                              and ur.role_id = role.role_id and ur.interface_id = s.interface_id and ur.status))
select h.organization_id, coalesce(to_jsonb(o) ->> 'organization_name', o.organization_code::text) as organization,
       h.auth_user_id, u.email,
       count(m.interface_id) as missing_count,
       string_agg(m.interface_code, ', ' order by m.interface_code) as missing,
       string_agg(m.interface_code, ', ' order by m.interface_code) filter (where m.in_scope) as in_golive01_scope,
       string_agg(m.interface_code, ', ' order by m.interface_code) filter (where not m.in_scope) as outside_scope,
       string_agg(m.interface_code, ', ' order by m.interface_code) filter (where m.via_other) as via_other_role,
       string_agg(m.interface_code, ', ' order by m.interface_code) filter (where m.in_scope and m.assignable) as assignable_now
from holders h
join admin.organization o on o.organization_id = h.organization_id
left join auth.users u on u.id = h.auth_user_id
left join missing m on m.auth_user_id = h.auth_user_id and m.organization_id = h.organization_id
group by h.organization_id, o.organization_id, h.auth_user_id, u.email
order by h.organization_id, u.email nulls last, h.auth_user_id;
