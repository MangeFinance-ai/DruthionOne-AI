-- ═══════════════════════════════════════════════════════════════════════════════
-- M-H LIVE READ-ONLY CAPTURE — application licensing / descendant allocation
--
-- Run in the Supabase SQL editor. Writes nothing, creates nothing, changes no
-- policy, trigger, grant, constraint, function or row. Takes only ACCESS SHARE.
-- Paste every result set back, in order.
--
-- 14 queries, labelled Q1 … Q14. Each is independently runnable; if the editor
-- returns only the last result set, run them one at a time.
-- ═══════════════════════════════════════════════════════════════════════════════


-- ── Q1 ── CAPTURE 1a: columns, types, nullability, defaults ─────────────────
select 'Q1' as q, a.attnum as ord, a.attname as column_name,
       format_type(a.atttypid, a.atttypmod)                      as data_type,
       case when a.attnotnull then 'NOT NULL' else 'nullable' end as nullability,
       coalesce(pg_get_expr(d.adbin, d.adrelid), '(none)')        as default_expr,
       a.attidentity as identity_, a.attgenerated as generated_
from pg_attribute a
left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
where a.attrelid = 'admin.organization_application'::regclass
  and a.attnum > 0 and not a.attisdropped
order by a.attnum;


-- ── Q2 ── CAPTURE 1b: every constraint — PK, UNIQUE, FK (with actions), CHECK ─
select 'Q2' as q, c.conname as constraint_name,
       case c.contype when 'p' then 'PRIMARY KEY' when 'u' then 'UNIQUE'
                      when 'f' then 'FOREIGN KEY' when 'c' then 'CHECK'
                      when 'x' then 'EXCLUDE' else c.contype::text end as kind,
       pg_get_constraintdef(c.oid) as definition,
       c.condeferrable as deferrable_, c.condeferred as initially_deferred,
       case c.confupdtype when 'a' then 'NO ACTION' when 'r' then 'RESTRICT'
                          when 'c' then 'CASCADE'  when 'n' then 'SET NULL'
                          when 'd' then 'SET DEFAULT' else null end as on_update,
       case c.confdeltype when 'a' then 'NO ACTION' when 'r' then 'RESTRICT'
                          when 'c' then 'CASCADE'  when 'n' then 'SET NULL'
                          when 'd' then 'SET DEFAULT' else null end as on_delete
from pg_constraint c
where c.conrelid = 'admin.organization_application'::regclass
order by c.contype, c.conname;


-- ── Q3 ── CAPTURE 1c: every index, including partial and expression indexes ──
select 'Q3' as q, i.relname as index_name, x.indisunique as is_unique,
       x.indisprimary as is_primary, x.indisvalid as is_valid,
       pg_get_indexdef(x.indexrelid) as definition,
       coalesce(pg_get_expr(x.indpred, x.indrelid), '(not partial)') as partial_predicate
from pg_index x
join pg_class i on i.oid = x.indexrelid
where x.indrelid = 'admin.organization_application'::regclass
order by i.relname;


-- ── Q4 ── CAPTURE 1d: the direct answer on uniqueness, plus RLS/owner/grants ──
-- ⚠️ THE UNIQUENESS ANSWER IS COMPUTED FROM pg_index / pg_constraint, NOT INFERRED.
--    A unique guarantee counts only if it is UNIQUE, VALID, and covers exactly the
--    two columns with no partial predicate.
with cols as (
  select x.indexrelid, x.indisunique, x.indisvalid, x.indpred,
         array_agg(a.attname::text order by k.ord) as key_cols   -- ::text: attname is `name`, and name[] has no @> against text[]
  from pg_index x
  join lateral unnest(x.indkey) with ordinality as k(attnum, ord) on true
  left join pg_attribute a on a.attrelid = x.indrelid and a.attnum = k.attnum
  where x.indrelid = 'admin.organization_application'::regclass
  group by x.indexrelid, x.indisunique, x.indisvalid, x.indpred
)
select 'Q4' as q, 1 as seq,
       'DB-LEVEL UNIQUENESS ON (organization_id, application_id)' as fact,
       case when exists (
              select 1 from cols
              where indisunique and indisvalid and indpred is null
                and key_cols @> array['organization_id','application_id']
                and array_length(key_cols,1) = 2)
            then 'YES — a valid, non-partial unique index covers exactly those two columns'
            when exists (
              select 1 from cols
              where indisunique and key_cols @> array['organization_id','application_id'])
            then 'PARTIAL/EXTENDED — a unique index mentions both columns but is partial, invalid, or has extra key columns; see Q3'
            else 'NO — there is NO database-level uniqueness guarantee for that pair' end as value
union all
select 'Q4', 2, 'RLS enabled',  (select relrowsecurity::text from pg_class where oid = 'admin.organization_application'::regclass)
union all
select 'Q4', 3, 'RLS FORCED',   (select relforcerowsecurity::text from pg_class where oid = 'admin.organization_application'::regclass)
union all
select 'Q4', 4, 'table owner',  (select pg_get_userbyid(relowner) from pg_class where oid = 'admin.organization_application'::regclass)
union all
select 'Q4', 5, 'relacl (grants)', (select coalesce(array_to_string(relacl, '  '), '(NULL = owner only)') from pg_class where oid = 'admin.organization_application'::regclass)
union all
select 'Q4', 6, 'per-role effective DML',
       (select string_agg(r.rolname || '=' ||
                 case when has_table_privilege(r.rolname, 'admin.organization_application', 'SELECT') then 'S' else '-' end ||
                 case when has_table_privilege(r.rolname, 'admin.organization_application', 'INSERT') then 'I' else '-' end ||
                 case when has_table_privilege(r.rolname, 'admin.organization_application', 'UPDATE') then 'U' else '-' end ||
                 case when has_table_privilege(r.rolname, 'admin.organization_application', 'DELETE') then 'D' else '-' end, '  ' order by r.rolname)
        from (values ('anon'),('authenticated'),('service_role'),('postgres')) r(rolname)
        where exists (select 1 from pg_roles where rolname = r.rolname))
union all
select 'Q4', 7, 'total rows', (select count(*)::text from admin.organization_application)
order by seq;


-- ── Q5 ── CAPTURE 1e: duplicate (organization_id, application_id) pairs ──────
select 'Q5' as q, oa.organization_id, o.organization_code, oa.application_id,
       a.application_code, count(*) as row_count,
       string_agg(oa.organization_application_id::text || ' status=' || oa.status::text
                  || ' default=' || oa.is_default::text, ' | ' order by oa.organization_application_id) as rows_detail
from admin.organization_application oa
left join admin.organization o on o.organization_id = oa.organization_id
left join admin.application  a on a.application_id  = oa.application_id
group by oa.organization_id, o.organization_code, oa.application_id, a.application_code
having count(*) > 1
order by 2, 4;

-- Q5b: the counts, so an empty Q5 is unambiguous.
select 'Q5b' as q,
       (select count(*) from (select 1 from admin.organization_application
                              group by organization_id, application_id having count(*) > 1) d) as duplicate_pair_count,
       (select coalesce(sum(n), 0) from (select count(*) as n from admin.organization_application
                              group by organization_id, application_id having count(*) > 1) d) as duplicate_row_count;


-- ── Q6 ── CAPTURE 2: live RLS policies, verbatim ────────────────────────────
-- ⚠️ pg_get_expr, NOT pg_policies.qual — the catalog expression as stored, so the
--    repository's two disagreeing records can be settled against the real thing.
select 'Q6' as q, p.polname as policy_name,
       case p.polcmd when 'r' then 'SELECT' when 'a' then 'INSERT' when 'w' then 'UPDATE'
                     when 'd' then 'DELETE' when '*' then 'ALL' end as command,
       case when p.polpermissive then 'PERMISSIVE' else 'RESTRICTIVE' end as permissiveness,
       coalesce((select string_agg(pg_get_userbyid(r), ', ' order by pg_get_userbyid(r)) from unnest(p.polroles) r), 'PUBLIC') as roles,
       coalesce(pg_get_expr(p.polqual,      p.polrelid), '(no USING)')      as using_expression,
       coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '(no WITH CHECK)') as with_check_expression
from pg_policy p
where p.polrelid = 'admin.organization_application'::regclass
order by p.polname;

-- Q6b: policy count, and the two candidate repository shapes, for a direct verdict.
select 'Q6b' as q,
       (select count(*) from pg_policy where polrelid = 'admin.organization_application'::regclass) as policy_count,
       (select bool_or(coalesce(pg_get_expr(polqual,polrelid),'') || coalesce(pg_get_expr(polwithcheck,polrelid),'') ~ 'fn_has_any_interface_privilege')
        from pg_policy where polrelid = 'admin.organization_application'::regclass) as mentions_fn_has_any_interface_privilege_20260913210000_shape,
       (select bool_or(coalesce(pg_get_expr(polqual,polrelid),'') || coalesce(pg_get_expr(polwithcheck,polrelid),'') ~ 'fn_can_access_organization')
        from pg_policy where polrelid = 'admin.organization_application'::regclass) as mentions_fn_can_access_organization_20260926150000_shape,
       (select bool_or(coalesce(pg_get_expr(polqual,polrelid),'') || coalesce(pg_get_expr(polwithcheck,polrelid),'') ~ 'fn_is_active_app_user')
        from pg_policy where polrelid = 'admin.organization_application'::regclass) as mentions_fn_is_active_app_user,
       (select bool_or(coalesce(pg_get_expr(polqual,polrelid),'') || coalesce(pg_get_expr(polwithcheck,polrelid),'') ~ 'fn_is_confirmed_administrator')
        from pg_policy where polrelid = 'admin.organization_application'::regclass) as mentions_fn_is_confirmed_administrator;


-- ── Q7 ── CAPTURE 3: live triggers on the table ─────────────────────────────
select 'Q7' as q, t.tgname as trigger_name,
       case when (t.tgtype & 2) <> 0 then 'BEFORE'
            when (t.tgtype & 64) <> 0 then 'INSTEAD OF' else 'AFTER' end as timing,
       concat_ws(' OR ',
         case when (t.tgtype & 4)  <> 0 then 'INSERT' end,
         case when (t.tgtype & 8)  <> 0 then 'DELETE' end,
         case when (t.tgtype & 16) <> 0 then 'UPDATE' end,
         case when (t.tgtype & 32) <> 0 then 'TRUNCATE' end) as events,
       case t.tgenabled when 'O' then 'enabled' when 'D' then 'DISABLED'
                        when 'R' then 'replica' when 'A' then 'always' end as enabled_state,
       t.tgfoid::regprocedure::text as function_signature,
       pg_get_userbyid(p.proowner)  as function_owner,
       p.prosecdef                  as security_definer,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as function_def_hash,
       pg_get_triggerdef(t.oid)     as trigger_definition,
       pg_get_functiondef(p.oid)    as function_body
from pg_trigger t
join pg_proc p on p.oid = t.tgfoid
where t.tgrelid = 'admin.organization_application'::regclass and not t.tgisinternal
order by t.tgname;

-- Q7b: the explicit count, so zero is stated rather than inferred from an empty grid.
select 'Q7b' as q,
       'organization_application trigger count = ' ||
       (select count(*)::text from pg_trigger
        where tgrelid = 'admin.organization_application'::regclass and not tgisinternal) as trigger_count;


-- ── Q8 ── CAPTURE 4: tenant-ceiling violations ──────────────────────────────
-- ⚠️ DESCENDANTS ONLY. The provider's own rows and tenant-root rows are excluded by
--    construction: a tenant root resolves to itself, the provider resolves to NULL.
--    A violation is an ACTIVE row on a descendant whose TENANT ROOT has no ACTIVE row
--    for the same application.
with prov as (select admin.fn_provider_organization_id() as provider_id),
classified as (
  select o.organization_id, o.organization_code, o.organization_name, o.status as org_status,
         admin.fn_tenant_root_organization_id(o.organization_id) as tenant_root_id,
         (select provider_id from prov) as provider_id
  from admin.organization o
),
descendants as (
  select * from classified
  where tenant_root_id is not null
    and tenant_root_id <> organization_id          -- excludes tenant roots
    and organization_id <> provider_id             -- excludes the provider
)
select 'Q8' as q,
       d.organization_id, d.organization_code,
       d.tenant_root_id, tr.organization_code as tenant_root_code,
       oa.application_id, a.application_code, a.application_name,
       a.status  as application_status,
       oa.status as child_row_status,
       coalesce(root_oa.status::text, 'MISSING') as tenant_root_row_status
from descendants d
join admin.organization_application oa on oa.organization_id = d.organization_id and oa.status = true
left join admin.organization  tr on tr.organization_id = d.tenant_root_id
left join admin.application    a on a.application_id  = oa.application_id
left join lateral (
  select r.status from admin.organization_application r
  where r.organization_id = d.tenant_root_id and r.application_id = oa.application_id
  order by r.status desc limit 1          -- an ACTIVE root row wins over an inactive one
) root_oa on true
where root_oa.status is distinct from true
order by d.organization_code, a.application_code;

-- Q8b: the counts.
with prov as (select admin.fn_provider_organization_id() as provider_id),
classified as (
  select o.organization_id,
         admin.fn_tenant_root_organization_id(o.organization_id) as tenant_root_id,
         (select provider_id from prov) as provider_id
  from admin.organization o
),
descendants as (
  select * from classified
  where tenant_root_id is not null and tenant_root_id <> organization_id and organization_id <> provider_id
),
rows_ as (
  select d.organization_id, oa.application_id,
         (select r.status from admin.organization_application r
          where r.organization_id = d.tenant_root_id and r.application_id = oa.application_id
          order by r.status desc limit 1) as root_status
  from descendants d
  join admin.organization_application oa on oa.organization_id = d.organization_id and oa.status = true
)
select 'Q8b' as q,
       count(*)                                                           as total_active_descendant_rows,
       count(*) filter (where root_status is true)                        as rows_inside_tenant_ceiling,
       count(*) filter (where root_status is distinct from true)          as rows_outside_tenant_ceiling,
       count(distinct organization_id) filter (where root_status is distinct from true) as distinct_affected_organizations,
       count(distinct application_id)  filter (where root_status is distinct from true) as distinct_affected_applications
from rows_;


-- ── Q9 ── CAPTURE 4b: rows on organizations outside the canonical hierarchy ──
-- fn_tenant_root_organization_id returns NULL, and the organization is not the provider.
select 'Q9' as q, o.organization_id, o.organization_code, o.organization_name,
       coalesce(o.parent_organization_id::text, 'NULL (root)') as parent,
       o.status as organization_status,
       count(oa.organization_application_id) as organization_application_rows,
       count(oa.organization_application_id) filter (where oa.status) as active_rows
from admin.organization o
left join admin.organization_application oa on oa.organization_id = o.organization_id
where admin.fn_tenant_root_organization_id(o.organization_id) is null
  and o.organization_id is distinct from admin.fn_provider_organization_id()
group by o.organization_id, o.organization_code, o.organization_name, o.parent_organization_id, o.status
order by o.organization_code;


-- ── Q10 ── CAPTURE 5a: active provisioning of INACTIVE applications ─────────
select 'Q10' as q, oa.organization_application_id, oa.organization_id, o.organization_code,
       oa.application_id, a.application_code, a.application_name,
       oa.status as provisioning_status, a.status as application_status, oa.is_default
from admin.organization_application oa
join admin.application  a on a.application_id  = oa.application_id
left join admin.organization o on o.organization_id = oa.organization_id
where oa.status = true and a.status = false
order by o.organization_code, a.application_code;

select 'Q10b' as q,
       (select count(*) from admin.organization_application oa
        join admin.application a on a.application_id = oa.application_id
        where oa.status = true and a.status = false) as active_rows_on_inactive_applications;


-- ── Q11 ── CAPTURE 5b: fn_switch_application live behaviour ─────────────────
select 'Q11' as q, p.oid::regprocedure::text as signature,
       pg_get_userbyid(p.proowner) as owner, p.prosecdef as security_definer,
       p.provolatile::text as volatility,
       coalesce(array_to_string(p.proacl, ' '), '(NULL = PUBLIC EXECUTE)') as acl,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       -- comment-stripped, so a mention in a comment cannot answer either question
       case when regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
                 ~ 'organization_application[^;]*\mstatus\M' then 'YES' else 'NO / not in that shape' end as checks_organization_application_status,
       case when regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
                 ~ '\madmin\.application\M[^;]*\mstatus\M' then 'YES' else 'NO — inactive applications are not filtered here' end as checks_application_status,
       pg_get_functiondef(p.oid) as definition
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.proname = 'fn_switch_application';


-- ── Q12 ── CAPTURE 6: fn_save_organization_application live behaviour ───────
select 'Q12' as q, p.oid::regprocedure::text as signature,
       pg_get_userbyid(p.proowner) as owner,
       case when p.prosecdef then 'SECURITY DEFINER' else 'SECURITY INVOKER' end as security,
       p.provolatile::text as volatility,
       coalesce(array_to_string(p.proconfig, ','), '(unpinned search_path)') as config,
       coalesce(array_to_string(p.proacl, ' '), '(NULL = PUBLIC EXECUTE)') as acl,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       case when pg_get_functiondef(p.oid) ~ 'already has that application' then 'YES (in-function, INSERT branch only)' else 'NO' end as duplicate_prevention,
       case when pg_get_functiondef(p.oid) ~ '\mpg_advisory_xact_lock\M' then 'YES' else 'NO' end as default_app_locking,
       case when regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
                 ~ '\mfn_tenant_root_organization_id\M|\mfn_provider_organization_id\M|\mparent_organization_id\M' then 'YES' else 'NO — no hierarchy is considered' end as hierarchy_aware,
       case when regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
                 ~ '\madmin\.application\M[^;]*\mstatus\M' then 'YES' else 'NO — application.status is not checked' end as checks_application_status,
       pg_get_functiondef(p.oid) as definition
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.proname = 'fn_save_organization_application';


-- ── Q13 ── CAPTURE 7: every live routine that WRITES organization_application ─
-- ⚠️ COMMENT-STRIPPED BEFORE MATCHING, so a header note naming the table is not
--    counted as a writer. Covers INSERT, UPDATE and DELETE separately.
with stripped as (
  select p.oid, p.oid::regprocedure::text as signature,
         pg_get_userbyid(p.proowner) as owner, p.prosecdef as security_definer,
         coalesce(array_to_string(p.proacl, ' '), '(NULL = PUBLIC EXECUTE)') as acl,
         left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
         regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g') as body
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  -- prokind = 'f' is NOT cosmetic: pg_get_functiondef() raises on an aggregate
  -- ("array_agg" is an aggregate function), and the planner may evaluate it before
  -- the namespace join filter is applied. Restricting pg_proc itself keeps the
  -- erroring call away from rows this query never wanted.
  where n.nspname = 'admin' and p.prokind = 'f'
)
select 'Q13' as q, signature, owner, security_definer, acl, def_hash,
       concat_ws(' + ',
         case when body ~* 'insert\s+into\s+admin\.organization_application' then 'INSERT' end,
         case when body ~* 'update\s+admin\.organization_application'        then 'UPDATE' end,
         case when body ~* 'delete\s+from\s+admin\.organization_application' then 'DELETE' end) as writes
from stripped
where body ~* '(insert\s+into|update|delete\s+from)\s+admin\.organization_application'
order by signature;

-- Q13b: readers too, so the full surface is on one page.
with stripped as (
  select p.oid::regprocedure::text as signature,
         regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g') as body
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  -- prokind = 'f' is NOT cosmetic: pg_get_functiondef() raises on an aggregate
  -- ("array_agg" is an aggregate function), and the planner may evaluate it before
  -- the namespace join filter is applied. Restricting pg_proc itself keeps the
  -- erroring call away from rows this query never wanted.
  where n.nspname = 'admin' and p.prokind = 'f'
)
select 'Q13b' as q, signature
from stripped
where body ~ '\morganization_application\M'
  and body !~* '(insert\s+into|update|delete\s+from)\s+admin\.organization_application'
order by signature;


-- ── Q14 ── Hierarchy shape, for reading everything above in context ─────────
select 'Q14' as q,
       o.organization_id, o.organization_code,
       coalesce(o.parent_organization_id::text, 'NULL') as parent_id,
       o.status as org_status,
       case when o.organization_id = admin.fn_provider_organization_id() then 'PROVIDER'
            when admin.fn_tenant_root_organization_id(o.organization_id) = o.organization_id then 'TENANT ROOT'
            when admin.fn_tenant_root_organization_id(o.organization_id) is null then 'NON-CANONICAL'
            else 'DESCENDANT of ' || admin.fn_tenant_root_organization_id(o.organization_id)::text end as position,
       (select count(*) from admin.organization_application oa where oa.organization_id = o.organization_id) as oa_rows,
       (select count(*) from admin.organization_application oa where oa.organization_id = o.organization_id and oa.status) as oa_active,
       (select string_agg(a.application_code || case when oa.status then '' else '(inactive)' end, ', ' order by a.application_code)
        from admin.organization_application oa
        join admin.application a on a.application_id = oa.application_id
        where oa.organization_id = o.organization_id) as applications
from admin.organization o
order by o.organization_code;
