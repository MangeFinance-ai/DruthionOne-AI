-- READ ONLY. Which fn_record_login_event body does this database hold?
--
-- Two migrations define druthion_test.fn_record_login_event(text, bigint, bigint)
-- with identical signatures and different bodies; 20260924100000 pins the
-- canonical one. This answers "which is installed right now" from the catalogue,
-- which is evidence, rather than from a migration list, which is a claim.
--
-- Paste into the SQL Editor. It writes nothing. One result set.

-- ⚠️ to_regprocedure resolves by TYPE signature. Matching
--    pg_get_function_identity_arguments against 'text, bigint, bigint' does not
--    work: that function includes argument names, so the comparison silently
--    matches nothing and every check reports 'n/a'.
with fn as (
  select o.oid, pg_get_functiondef(o.oid) as def
  from (select to_regprocedure('druthion_test.fn_record_login_event(text, bigint, bigint)') as oid) o
  where o.oid is not null
),
checks(seq, check_name, expected, actual) as (
            select 1, 'fn_record_login_event(text, bigint, bigint) is installed',
                   'yes', case when exists (select 1 from fn) then 'yes' else 'NO' end

  union all select 2, 'How many overloads of fn_record_login_event exist (any signature)',
                   '1',
                   (select count(*)::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                    where n.nspname = 'druthion_test' and p.proname = 'fn_record_login_event')

  union all select 3, 'Installed body stamps app_user.last_login_at',
                   'yes',
                   coalesce((select case when position('last_login_at' in def) > 0 then 'yes' else 'NO — this is the 20260916140000 body' end from fn), 'n/a')

  union all select 4, 'app_user.last_login_at column exists',
                   'yes',
                   case when exists (select 1 from information_schema.columns
                                     where table_schema = 'druthion_test' and table_name = 'app_user'
                                       and column_name = 'last_login_at') then 'yes' else 'NO' end

  union all select 5, 'Function is SECURITY DEFINER with a pinned search_path',
                   'yes',
                   coalesce((select case when def like '%SECURITY DEFINER%' and def like '%search_path%' then 'yes' else 'NO' end from fn), 'n/a')

  union all select 6, 'EXECUTE is granted to authenticated and not to anon/public',
                   'yes',
                   coalesce((select case
                     when has_function_privilege('authenticated', oid, 'EXECUTE')
                      and not has_function_privilege('anon', oid, 'EXECUTE') then 'yes'
                     else 'NO — check the grants' end from fn), 'n/a')

  union all select 7, 'fn_record_logout_event(text) overload count',
                   '1',
                   (select count(*)::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                    where n.nspname = 'druthion_test' and p.proname = 'fn_record_logout_event')

  -- ⚠️ Counted through query_to_xml, not a direct reference. A plain
  --    `select ... from app_user where last_login_at is not null` fails to PARSE when
  --    the column is absent, which is exactly the database this probe is most needed
  --    on -- the whole probe would error instead of reporting check 3.
  union all select 8, 'Rows in app_user with a non-null last_login_at (evidence the stamping runs)',
                   'informational',
                   case when exists (select 1 from information_schema.columns
                                     where table_schema = 'druthion_test' and table_name = 'app_user'
                                       and column_name = 'last_login_at')
                        then (xpath('/row/c/text()', query_to_xml(
                               'select count(*) as c from druthion_test.app_user where last_login_at is not null',
                               false, true, '')))[1]::text
                        else 'column absent' end
)
select seq, check_name, expected, actual,
       case when seq = 8 then 'REVIEW'
            when actual = expected then 'PASS' else 'FAIL' end as verdict
from checks
order by seq;
