-- READ-ONLY PREVIEW (writes nothing). Duplicate admin.user_role grants, by the key a unique index would use.
--
-- The live table has NO uniqueness on a grant (the old numeric unique rules went with the numeric columns). The same (login, role, organization, application, module, interface) can therefore be stored
-- more than once. The Auth-UUID evaluators already treat duplicates as ONE grant, so this changes no access -- but a unique index cannot be created until the duplicates are resolved, and that
-- resolution is a data change that needs its own approval (it is NOT part of the cutover migrations).
--
-- Run:  supabase db query --linked -f supabase/repairs/20261007_user_role_dedupe_preview.sql      (SELECT only)
--
-- Proposed resolution (NOT applied): within each group keep ONE row -- an active one if any exists, otherwise the earliest -- and delete the others. Nothing is merged, no role is added.
with keyed as (
  select user_role_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, created_at,
         count(*)                                   over w as group_size,
         count(*) filter (where status)             over w as active_in_group,
         row_number() over (w order by status desc, created_at, user_role_id) as keep_rank
  from admin.user_role
  window w as (partition by auth_user_id, role_id, organization_id, application_id, module_id, interface_id)
)
select 'groups with duplicates'            as metric, count(distinct (auth_user_id, role_id, organization_id, application_id, module_id, interface_id))::text as value from keyed where group_size > 1
union all select 'rows that would be removed', count(*)::text from keyed where group_size > 1 and keep_rank > 1
union all select 'of those, ACTIVE rows (an active duplicate of an active row)', count(*)::text from keyed where group_size > 1 and keep_rank > 1 and status
union all select 'groups holding more than one ACTIVE row', count(distinct (auth_user_id, role_id, organization_id, application_id, module_id, interface_id))::text from keyed where active_in_group > 1
union all select 'largest group', coalesce(max(group_size), 0)::text from keyed;

-- the ten largest groups, for eyeballing
select auth_user_id, role_id, organization_id, application_id, module_id, interface_id, count(*) as copies, count(*) filter (where status) as active_copies
from admin.user_role
group by auth_user_id, role_id, organization_id, application_id, module_id, interface_id
having count(*) > 1
order by copies desc, auth_user_id
limit 10;
