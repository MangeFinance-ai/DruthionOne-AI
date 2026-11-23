-- Stage 2C audit 21 -- F8. Who is affected by the Stage 2C.0 authorization
-- correction, and is it safe to deploy?
--
-- ============================================================================
-- WHAT THIS ANSWERS
-- ============================================================================
-- 20260915100000 moves `receipt` / `receipt_allocation` from MFIN_MI_RECEIPT to
-- MFIN_MI_PAYMENT. There is no receipt DATA to lose access to (audit 15: 0
-- rows), so the risk is not exposure -- it is that a real user's page stops or
-- starts working. This file measures exactly that, and classifies the deploy.
--
-- ============================================================================
-- ⚠️ IT CALLS THE AUTHORITY RATHER THAN REIMPLEMENTING IT
-- ============================================================================
-- Entitlement here is NOT "holds a role that grants the interface". The RLS
-- policies call `fn_has_interface_privilege_in_org`, which calls
-- `fn_effective_interface_privileges(user_id, organization_id)`, and that
-- function requires a `user_role` row naming THAT INTERFACE in THAT
-- ORGANIZATION -- the assignment is per (user, role, organization, interface).
-- It also expands FULL_ACCESS into CREATE/READ/UPDATE/DELETE.
--
-- Re-deriving that join here would be a second implementation of the
-- authorization rule, free to drift from the one the database actually
-- enforces. So this file CALLS it. The answer is authoritative by construction.
--
-- ⚠️ THERE IS NO ADMINISTRATOR BYPASS AT THE RLS LAYER. Every Stage 2A policy
--    calls `fn_has_interface_privilege_in_org` and nothing else -- no
--    `fn_is_confirmed_administrator()` branch, no `using (true)`. An admin
--    reaches these tables only through an explicit grant, exactly like everyone
--    else, so admins appear in the matrix below on the same terms.
--
-- READ-ONLY. ONE result set. No psql meta-commands.

with target_iface as (
  select ai.interface_id, ai.interface_code
  from druthion_test.application_interface ai
  join druthion_test.application app on app.application_id = ai.application_id
  where app.application_code = 'MFIN'
    and ai.interface_code in ('MFIN_MI_PAYMENT', 'MFIN_MI_RECEIPT')
),

-- Every (user, organization) pair that has any role assignment at all. The
-- effective-privilege function is asked once per pair.
candidate as (
  select distinct ur.user_id, ur.organization_id
  from druthion_test.user_role ur
  where ur.status = true
),

effective as (
  select c.user_id,
         c.organization_id,
         ti.interface_code,
         p.privilege_code
  from candidate c
  cross join lateral druthion_test.fn_effective_interface_privileges(c.user_id, c.organization_id) fp
  join target_iface ti on ti.interface_id = fp.interface_id
  join druthion_test.privilege p on p.privilege_id = fp.privilege_id
),

-- One row per (user, organization), with each code's privilege set.
holder as (
  select e.user_id,
         e.organization_id,
         string_agg(distinct e.privilege_code, ',' order by e.privilege_code)
           filter (where e.interface_code = 'MFIN_MI_PAYMENT') as mi_payment,
         string_agg(distinct e.privilege_code, ',' order by e.privilege_code)
           filter (where e.interface_code = 'MFIN_MI_RECEIPT') as mi_receipt
  from effective e
  group by e.user_id, e.organization_id
),

classified as (
  select h.*,
         au.display_name,
         au.email,
         au.status as user_active,
         o.organization_name,
         -- The roles that produced it, for the report only. Never for the verdict.
         (select string_agg(distinct r.role_code, ', ' order by r.role_code)
            from druthion_test.user_role ur2
            join druthion_test.role r on r.role_id = ur2.role_id
            join target_iface t2 on t2.interface_id = ur2.interface_id
           where ur2.user_id = h.user_id
             and ur2.organization_id = h.organization_id
             and ur2.status = true) as via_roles,
         case
           when h.mi_payment is not null and h.mi_receipt is not null
             then 'NONE -- holds both codes'
           when h.mi_payment is not null and h.mi_receipt is null
             then 'GAINS canonical AR settlement access (correct -- this is the settlement page)'
           when h.mi_payment is null and h.mi_receipt is not null
             then '*** LOSES canonical AR settlement access -- needs MFIN_MI_PAYMENT before deploy ***'
           else 'NONE -- holds neither'
         end as impact
  from holder h
  join druthion_test.app_user au on au.user_id = h.user_id
  left join druthion_test.organization o on o.organization_id = h.organization_id
),

tally as (
  select
    count(*) filter (where mi_receipt is not null and mi_payment is null)                     as losing,
    count(*) filter (where mi_receipt is not null and mi_payment is null and user_active)     as losing_active,
    count(*) filter (where mi_payment is not null and mi_receipt is null)                     as gaining,
    count(*) filter (where mi_payment is not null and mi_receipt is not null)                 as both_codes,
    count(*)                                                                                  as holders
  from classified
),

verdict as (
  select case
    when holders = 0
      then 'SAFE -- nobody holds either code in any organization. Deploying changes nothing for any user.'
    when losing_active = 0
      then 'SAFE -- no ACTIVE user depends solely on MFIN_MI_RECEIPT. Every settlement user already holds MFIN_MI_PAYMENT.'
    else 'SAFE WITH ENTITLEMENT MIGRATION -- ' || losing_active ||
         ' active (user, organization) pair(s) hold MFIN_MI_RECEIPT but NOT MFIN_MI_PAYMENT. ' ||
         'They lose canonical AR settlement access on deploy. Grant MFIN_MI_PAYMENT to exactly those, ' ||
         'matching their existing MFIN_MI_RECEIPT privileges -- no broader. Do not weaken the corrected RLS.'
  end as text,
    holders, both_codes, gaining, losing, losing_active
  from tally
)

-- ── One result set: the impact matrix, then the verdict ────────────────────
select 1 as ord,
       'IMPACT' as section,
       c.organization_id::text || ' · ' || coalesce(c.organization_name, '(unnamed)') as scope,
       c.display_name || case when c.user_active then '' else '  [INACTIVE]' end as who,
       coalesce(c.via_roles, '(none)')      as via_roles,
       coalesce(c.mi_payment, '—')          as mi_payment,
       coalesce(c.mi_receipt, '—')          as mi_receipt,
       c.impact                             as impact
from classified c

union all

select 2, 'TOTALS', '', '', '',
       v.holders::text || ' holder pair(s)',
       v.both_codes::text || ' both / ' || v.gaining::text || ' payment-only / ' || v.losing::text || ' receipt-only',
       v.losing_active::text || ' ACTIVE receipt-only (the ones that matter)'
from verdict v

union all

select 3, 'VERDICT', '', '', '', '', '', v.text
from verdict v

order by ord, scope, who;
