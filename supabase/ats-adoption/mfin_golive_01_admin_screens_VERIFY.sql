-- Read-only verify for mfin_golive_01_admin_screens_PROPOSED.sql. Selects only.
-- Queries 1 and 3 read the ledger, so they need go-live 01 applied. Before applying, use
-- mfin_golive_admin_screens_missing_QUERY.sql (the same picture as query 2).

-- 1. What go-live 01 added, per organization and user (active_now must equal added).
select l.organization_id, l.auth_user_id, count(*) as added, count(*) filter (where ur.status) as active_now,
       string_agg(l.interface_code, ', ' order by l.interface_code) as screens, min(l.inserted_at) as inserted_at, min(l.inserted_by) as inserted_by
from mfin.user_role_assignment_ledger l left join admin.user_role ur using (user_role_id)
where l.change_code = 'GOLIVE-01'
group by 1, 2 order by 1, 2;

-- 2. MFIN_ADMIN holders in the go-live organizations still missing one of the eight screens (expect none).
select h.organization_id, h.auth_user_id, s.code as missing
from (select distinct ur.auth_user_id, ur.organization_id from admin.user_role ur join admin.role r on r.role_id = ur.role_id
      where r.role_code::text = 'MFIN_ADMIN' and ur.status and ur.organization_id in (178, 179, 180, 181, 220)) h
cross join (values ('MFIN_ACC_BANK_RECON'), ('MFIN_ACC_BANK_STATEMENT'), ('MFIN_ACC_TRANSFER'), ('MFIN_ADM_BANK_ACCOUNT'),
  ('MFIN_ADM_SETUP'), ('MFIN_MI_STATEMENT'), ('MFIN_MO_STATEMENT'), ('MFIN_MI_RECURRING_INVOICE')) s(code)
where not exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
                  join admin.application_interface ai on ai.interface_id = ur.interface_id
                  where ur.auth_user_id = h.auth_user_id and ur.organization_id = h.organization_id and r.role_code::text = 'MFIN_ADMIN'
                    and ai.interface_code::text = s.code and ur.status)
order by 1, 2, 3;

-- 3. Recorded rows the platform's rule would no longer accept today, or outside the go-live organizations (expect none).
select l.organization_id, l.auth_user_id, l.interface_code,
       admin.fn_is_valid_user_role_assignment(l.auth_user_id, l.role_id, l.organization_id, l.application_id, l.module_id, l.interface_id) as valid_today
from mfin.user_role_assignment_ledger l
where not admin.fn_is_valid_user_role_assignment(l.auth_user_id, l.role_id, l.organization_id, l.application_id, l.module_id, l.interface_id)
   or l.organization_id not in (178, 179, 180, 181, 220)
order by 1, 2, 3;
