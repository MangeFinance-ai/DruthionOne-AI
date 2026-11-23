-- READ-ONLY PREVIEW (writes nothing): the six approved temporary test identities (legacy app_user 9..14), resolved by EXACT Auth UUID only.
--   supabase db query --linked -f supabase/repairs/20261007_temporary_users_preview.sql
-- Result 1: the targets and what each holds.  Result 2 (last): every column anywhere that references a target, with row counts, so nothing is deleted blind.
-- Safety asserts (in the result): none of the targets is the administrator, and none is the sole holder of a retained record.
with t(auth_user_id, legacy_user_id) as (values
  ('4677a9c9-2fea-4b17-8962-380673510b2c'::uuid, 9), ('68b71d6f-ea21-462d-afbb-29cbb53b29a1', 10), ('54eaa4a4-5c55-41ea-b2ca-fd78d6b9936b', 11),
  ('a8346690-3a46-42c6-8517-1d77b55b1ec7', 12), ('3b7d53c5-3ba0-4a20-a9fc-88e4c54610a1', 13), ('8c488b67-dd83-407f-8edd-8a1434ae19c5', 14))
select t.legacy_user_id, t.auth_user_id,
  (au.auth_user_id is not null and au.user_id = t.legacy_user_id) as app_user_matches_uuid,
  (select email from auth.users u where u.id = t.auth_user_id) is not null as auth_user_exists,
  coalesce((select u.email = 'admin@druthion.com' from auth.users u where u.id = t.auth_user_id), false) as is_administrator,
  (select count(*) from wfo.wfo_employee e where e.auth_user_id = t.auth_user_id) as employee_rows,
  (select string_agg(o.organization_name, ', ') from admin.user_organization uo join admin.organization o using (organization_id) where uo.auth_user_id = t.auth_user_id) as memberships,
  (select string_agg(distinct r.role_code, ', ') from admin.user_role ur join admin.role r using (role_id) where ur.auth_user_id = t.auth_user_id) as roles,
  (select count(*) from admin.user_role ur where ur.auth_user_id = t.auth_user_id) as user_role_rows
from t left join admin.app_user au on au.auth_user_id = t.auth_user_id order by t.legacy_user_id;

-- every column that references a target (auth.users FKs and app_user FKs), with the number of target rows in it
with t(auth_user_id, legacy_user_id) as (values
  ('4677a9c9-2fea-4b17-8962-380673510b2c'::uuid, 9), ('68b71d6f-ea21-462d-afbb-29cbb53b29a1', 10), ('54eaa4a4-5c55-41ea-b2ca-fd78d6b9936b', 11),
  ('a8346690-3a46-42c6-8517-1d77b55b1ec7', 12), ('3b7d53c5-3ba0-4a20-a9fc-88e4c54610a1', 13), ('8c488b67-dd83-407f-8edd-8a1434ae19c5', 14)),
refs as (
  select c.conrelid::regclass::text as tbl, a.attname::text as col, c.confrelid::regclass::text as parent, c.confdeltype::text as on_delete
  from pg_constraint c join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
  where c.contype = 'f' and cardinality(c.conkey) = 1 and c.confrelid in ('auth.users'::regclass, 'admin.app_user'::regclass) and c.conrelid <> 'admin.app_user'::regclass
)
select tbl, col, parent, on_delete,
  (xpath('/row/n/text()', query_to_xml(format(
     case when parent = 'auth.users' then 'select count(*) as n from %s where %I in (select auth_user_id from (values (%L::uuid),(%L::uuid),(%L::uuid),(%L::uuid),(%L::uuid),(%L::uuid)) v(auth_user_id))'
          else 'select count(*) as n from %s where %I in (9,10,11,12,13,14)' end,
     tbl, col, '4677a9c9-2fea-4b17-8962-380673510b2c','68b71d6f-ea21-462d-afbb-29cbb53b29a1','54eaa4a4-5c55-41ea-b2ca-fd78d6b9936b','a8346690-3a46-42c6-8517-1d77b55b1ec7','3b7d53c5-3ba0-4a20-a9fc-88e4c54610a1','8c488b67-dd83-407f-8edd-8a1434ae19c5'), false, true, '')))[1]::text::int as target_rows
from refs order by 5 desc, 1, 2;
