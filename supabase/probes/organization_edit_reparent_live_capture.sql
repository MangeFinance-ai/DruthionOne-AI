-- ═══════════════════════════════════════════════════════════════════════════════
-- OH-3.1 — ORGANIZATION EDIT / REPARENT AUTHORITY: LIVE READ-ONLY CAPTURE
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHY THIS EXISTS
--   The OH-3.1 audit answered every question it could from the repository. Three
--   objects it depends on have NO definition anywhere in this repository — they are
--   live-only, like fn_protect_role_scope and uq_user_organization_user_org before
--   them — and one question (which COLUMNS a client role may actually UPDATE) has no
--   repository evidence at all:
--
--     admin.fn_can_update_organization(bigint,bigint)   pinned at hash 51edacd09550
--                                                       by M-F/M-G/M-H preflights,
--                                                       body never written down
--     admin.fn_can_access_organization(bigint)          pinned at ae6d62d2e135
--     admin.fn_move_organization_sibling(bigint,text)   pinned at 6268bab9572c; the
--                                                       repo holds only the older
--                                                       druthion_test body
--     column-level privileges on admin.organization     PostgREST honours column
--                                                       GRANTs, so this decides what
--                                                       a generic UPDATE can touch
--
--   The audit states what it could prove and marks the rest OPEN. This capture closes
--   it. Nothing in OH-3.1 should be implemented before its output is read.
--
-- ⚠️ OVERLAP WITH OH-0 IS DELIBERATE, AND SMALL. supabase/probes/oh_organization_hub_
--    live_capture.sql already dumps the four fn_can_* bodies (Q11/Q12), the
--    admin.organization policies and the trigger inventory. Q1–Q3 below repeat only
--    the three of those that OH-3.1 actually turns on, so this run answers the
--    reparent question by itself rather than requiring two files to be cross-read.
--    Everything from Q4 onward is new.
--
-- ⚠️ READ ONLY. Every statement is a SELECT against the catalogue or against
--    admin.organization. No INSERT, UPDATE, DELETE, DDL, GRANT or set_config appears
--    anywhere in this file. It creates nothing and drops nothing.
--
-- ⚠️ RUNNABLE DIRECTLY IN THE SUPABASE SQL EDITOR. No psql meta-commands (\i, \echo,
--    \pset). Each query is labelled with its output id so the results can be pasted
--    back and matched to the audit's open questions.
--
-- ⚠️ THE NORMALIZED HASH IS THE SAME ONE EVERY OTHER SLICE USES:
--    left(md5(CRLF→LF, then bare-CR→LF, of pg_get_functiondef), 12). It is what the
--    M-F and M-G preflights compare against, so a value here that differs from the
--    pinned hash means the live object has been edited since those migrations ran.
-- ═══════════════════════════════════════════════════════════════════════════════


-- ═════════════════════════════════════════════════════════════════════════════
-- Q1 — THE AUTHORIZATION LAYER FOR UPDATE: posture of the two fn_can_* helpers
--      the organization_update policy actually calls.                  (output A)
-- ═════════════════════════════════════════════════════════════════════════════
with wanted(sig, pinned_hash) as (
  values ('admin.fn_can_update_organization(bigint,bigint)', '51edacd09550'),
         ('admin.fn_can_access_organization(bigint)',        'ae6d62d2e135'),
         ('admin.fn_move_organization_sibling(bigint,text)', '6268bab9572c'),
         ('admin.fn_has_any_interface_privilege(text[],text)', null),
         ('admin.fn_has_interface_privilege_in_org(bigint,text[],text)', null),
         ('admin.fn_authorized_organizations()',             null),
         ('admin.fn_tenant_root_organization_id(bigint)',    'c18594894495'),
         ('admin.fn_provider_organization_id()',             null),
         ('admin.fn_is_confirmed_administrator()',           null)
),
resolved as materialized (
  select w.sig, w.pinned_hash, to_regprocedure(w.sig) as oid_ from wanted w
)
select 'Q1' as q,
       r.sig                                                      as signature,
       case when r.oid_ is null then 'ABSENT' else 'PRESENT' end  as presence,
       case when p.oid is null then null else pg_get_userbyid(p.proowner) end as owner,
       case when p.oid is null then null
            when p.prosecdef then 'SECURITY DEFINER' else 'SECURITY INVOKER' end as security_mode,
       case p.provolatile when 'i' then 'IMMUTABLE' when 's' then 'STABLE'
                          when 'v' then 'VOLATILE' else null end  as volatility,
       coalesce(array_to_string(p.proconfig, ', '), '(search_path NOT pinned)') as config_settings,
       coalesce(array_to_string(p.proacl, ' '), '(null proacl — owner-only plus schema defaults)') as acl,
       has_function_privilege('authenticated', r.oid_, 'EXECUTE')  as authenticated_can_execute,
       has_function_privilege('anon',          r.oid_, 'EXECUTE')  as anon_can_execute,
       has_function_privilege('public',        r.oid_, 'EXECUTE')  as public_can_execute,
       r.pinned_hash                                              as hash_pinned_by_migrations,
       case when p.oid is null then null
            else left(md5(replace(replace(pg_get_functiondef(p.oid), chr(13) || chr(10), chr(10)),
                                  chr(13), chr(10))), 12) end     as live_normalized_hash
from resolved r
left join pg_proc p on p.oid = r.oid_ and p.prokind in ('f','p')
order by r.sig;


-- ═════════════════════════════════════════════════════════════════════════════
-- Q2 — THE EXACT BODIES. This is the question the audit could not answer.
--      Does fn_can_update_organization authorize the DESTINATION parent, or only
--      the organization being edited?                                 (output B)
-- ⚠️ pg_get_functiondef OUTPUT IS THE AUTHORITY. Do not summarize these bodies
--    back into the audit; a description of a predicate cannot be turned back into
--    the predicate, and OH-3.1's recommendation turns on the exact text.
-- ═════════════════════════════════════════════════════════════════════════════
with wanted(sig) as (
  values ('admin.fn_can_update_organization(bigint,bigint)'),
         ('admin.fn_can_access_organization(bigint)'),
         ('admin.fn_move_organization_sibling(bigint,text)'),
         ('admin.fn_has_any_interface_privilege(text[],text)'),
         ('admin.fn_has_interface_privilege_in_org(bigint,text[],text)')
),
present as materialized (
  select w.sig, p.oid as poid
  from wanted w
  join pg_proc p on p.oid = to_regprocedure(w.sig) and p.prokind in ('f','p')
)
select 'Q2' as q,
       pr.sig as signature,
       left(md5(replace(replace(pg_get_functiondef(pr.poid), chr(13) || chr(10), chr(10)),
                        chr(13), chr(10))), 12) as normalized_hash,
       pg_get_functiondef(pr.poid)              as exact_definition
from present pr
order by pr.sig;


-- ═════════════════════════════════════════════════════════════════════════════
-- Q3 — EVERY RLS POLICY ON admin.organization, USING and WITH CHECK in full.
--      The M-F preflight asserts only the SHAPE (that WITH CHECK mentions
--      fn_can_update_organization); this is the whole expression.      (output C)
-- ═════════════════════════════════════════════════════════════════════════════
select 'Q3' as q,
       c.relname::text                                                  as table_name,
       c.relrowsecurity                                                 as rls_enabled,
       c.relforcerowsecurity                                            as rls_forced,
       pol.polname::text                                                as policy_name,
       case pol.polcmd when 'r' then 'SELECT' when 'a' then 'INSERT'
                       when 'w' then 'UPDATE' when 'd' then 'DELETE'
                       when '*' then 'ALL' else pol.polcmd::text end    as command,
       coalesce((select string_agg(pg_get_userbyid(r), ', ' order by pg_get_userbyid(r))
                 from unnest(pol.polroles) r), 'PUBLIC')                as roles,
       coalesce(pg_get_expr(pol.polqual,      pol.polrelid), '(no USING)')      as using_expression,
       coalesce(pg_get_expr(pol.polwithcheck, pol.polrelid), '(no WITH CHECK)') as with_check_expression
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
left join pg_policy pol on pol.polrelid = c.oid
where n.nspname = 'admin' and c.relname = 'organization'
order by pol.polname;


-- ═════════════════════════════════════════════════════════════════════════════
-- Q4 — COLUMN-LEVEL PRIVILEGES ON admin.organization.                  (output D)
--
-- ⚠️ THIS IS THE QUESTION WITH NO REPOSITORY EVIDENCE AT ALL, AND IT DECIDES WHAT
--    A GENERIC UPDATE CAN REACH. PostgREST issues the UPDATE as the client role, so
--    a column the role has no UPDATE privilege on is refused before any policy or
--    trigger is consulted. If `authenticated` holds UPDATE only on a subset of
--    columns, part of OH-3.1's recommendation is already enforced and the audit
--    should say so; if it holds table-wide UPDATE, nothing but the policy and the
--    trigger stands between the browser and every column.
-- ═════════════════════════════════════════════════════════════════════════════
with cols as (
  select a.attname::text as column_name, a.attnum, format_type(a.atttypid, a.atttypmod) as data_type,
         a.attnotnull as not_null
  from pg_attribute a
  join pg_class c on c.oid = a.attrelid
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'admin' and c.relname = 'organization'
    and a.attnum > 0 and not a.attisdropped
),
roles(role_name) as (values ('authenticated'), ('anon'), ('service_role'), ('public'))
select 'Q4' as q,
       cols.column_name,
       cols.data_type,
       cols.not_null,
       roles.role_name,
       has_column_privilege(roles.role_name, 'admin.organization', cols.column_name, 'SELECT') as can_select,
       has_column_privilege(roles.role_name, 'admin.organization', cols.column_name, 'INSERT') as can_insert,
       has_column_privilege(roles.role_name, 'admin.organization', cols.column_name, 'UPDATE') as can_update
from cols cross join roles
order by cols.attnum, roles.role_name;


-- ═════════════════════════════════════════════════════════════════════════════
-- Q5 — TABLE-LEVEL GRANTS ON admin.organization, as stored.            (output E)
-- ═════════════════════════════════════════════════════════════════════════════
select 'Q5' as q,
       n.nspname::text || '.' || c.relname::text                        as table_name,
       pg_get_userbyid(c.relowner)                                      as owner,
       coalesce(array_to_string(c.relacl, ' '), '(null relacl — owner-only plus schema defaults)') as acl
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'admin' and c.relname = 'organization';


-- ═════════════════════════════════════════════════════════════════════════════
-- Q6 — EVERY TRIGGER ON admin.organization, with its event bitmask decoded.
--      M-F widened trg_protect_organization_hierarchy from
--      `UPDATE OF parent_organization_id` to `UPDATE OF parent_organization_id,
--      status`; this shows which columns the live trigger actually watches, and
--      whether any OTHER trigger touches the table.                    (output F)
-- ⚠️ tgtype IS A BITMASK: bit 0 = ROW, 1 = BEFORE, 2 = INSERT, 3 = DELETE,
--    4 = UPDATE, 5 = TRUNCATE, 6 = INSTEAD OF. tgattr lists the UPDATE OF columns.
-- ═════════════════════════════════════════════════════════════════════════════
select 'Q6' as q,
       t.tgname::text                                                    as trigger_name,
       case when (t.tgtype::int & 1) > 0 then 'ROW' else 'STATEMENT' end as level_,
       case when (t.tgtype::int & 64) > 0 then 'INSTEAD OF'
            when (t.tgtype::int & 2)  > 0 then 'BEFORE' else 'AFTER' end as timing,
       array_to_string(array_remove(array[
         case when (t.tgtype::int &  4) > 0 then 'INSERT' end,
         case when (t.tgtype::int &  8) > 0 then 'DELETE' end,
         case when (t.tgtype::int & 16) > 0 then 'UPDATE' end,
         case when (t.tgtype::int & 32) > 0 then 'TRUNCATE' end], null), '/')  as events,
       coalesce((select string_agg(a.attname, ', ' order by a.attnum)
                 from unnest(t.tgattr::int2[]) col
                 join pg_attribute a on a.attrelid = t.tgrelid and a.attnum = col),
                '(all columns)')                                         as update_of_columns,
       case t.tgenabled when 'O' then 'ENABLED (origin)' when 'D' then 'DISABLED'
                        when 'R' then 'ENABLED (replica)' when 'A' then 'ENABLED (always)'
                        else t.tgenabled::text end                        as enabled_state,
       np.nspname::text || '.' || p.proname::text                         as trigger_function,
       left(md5(replace(replace(pg_get_functiondef(p.oid), chr(13) || chr(10), chr(10)),
                        chr(13), chr(10))), 12)                           as function_normalized_hash,
       pg_get_triggerdef(t.oid)                                           as exact_trigger_definition
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
join pg_proc p on p.oid = t.tgfoid
join pg_namespace np on np.oid = p.pronamespace
where n.nspname = 'admin' and c.relname = 'organization' and not t.tgisinternal
order by t.tgname;


-- ═════════════════════════════════════════════════════════════════════════════
-- Q7 — THE HIERARCHY TRIGGER BODY, in full.                           (output G)
--      The repository holds M-G's text (hash 7bf95f66229e). This proves the live
--      body is still that one and has not been edited since.
-- ═════════════════════════════════════════════════════════════════════════════
select 'Q7' as q,
       'admin.fn_protect_organization_hierarchy()'                       as signature,
       left(md5(replace(replace(pg_get_functiondef(p.oid), chr(13) || chr(10), chr(10)),
                        chr(13), chr(10))), 12)                          as live_normalized_hash,
       '7bf95f66229e'                                                    as hash_pinned_by_M_G,
       pg_get_functiondef(p.oid)                                         as exact_definition
from pg_proc p
where p.oid = to_regprocedure('admin.fn_protect_organization_hierarchy()');


-- ═════════════════════════════════════════════════════════════════════════════
-- Q8 — CONSTRAINTS AND INDEXES ON admin.organization.                 (output H)
--      Specifically: the display_order uniqueness that a reparent must not break,
--      and the organization_code uniqueness that decides whether a code edit is
--      structurally safe.
-- ═════════════════════════════════════════════════════════════════════════════
select 'Q8a' as q,
       con.conname::text                          as constraint_name,
       case con.contype when 'p' then 'PRIMARY KEY' when 'u' then 'UNIQUE'
                        when 'f' then 'FOREIGN KEY' when 'c' then 'CHECK'
                        when 'x' then 'EXCLUDE' else con.contype::text end as constraint_type,
       pg_get_constraintdef(con.oid)              as definition
from pg_constraint con
join pg_class c on c.oid = con.conrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'admin' and c.relname = 'organization'
order by con.contype, con.conname;

select 'Q8b' as q,
       i.relname::text                            as index_name,
       idx.indisunique                            as is_unique,
       idx.indisprimary                           as is_primary,
       idx.indisvalid                             as is_valid,
       pg_get_indexdef(idx.indexrelid)            as definition
from pg_index idx
join pg_class i on i.oid = idx.indexrelid
join pg_class c on c.oid = idx.indrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'admin' and c.relname = 'organization'
order by i.relname;


-- ═════════════════════════════════════════════════════════════════════════════
-- Q9 — TOPOLOGY, so the truth table in the audit can be written against real ids
--      instead of hypothetical ones.                                   (output I)
-- ⚠️ NO NAMES OR ADDRESSES BEYOND WHAT THE HIERARCHY NEEDS. This is structure:
--    who the provider is, which rows are tenant roots, which are descendants, and
--    which sit outside the canonical hierarchy entirely.
-- ═════════════════════════════════════════════════════════════════════════════
select 'Q9' as q,
       o.organization_id,
       o.parent_organization_id,
       o.organization_code,
       o.status,
       o.display_order,
       admin.fn_tenant_root_organization_id(o.organization_id)           as tenant_root,
       case when o.organization_id = admin.fn_provider_organization_id() then 'PROVIDER'
            when o.parent_organization_id = admin.fn_provider_organization_id() then 'TENANT ROOT'
            when o.parent_organization_id is null then 'NON-PROVIDER ROOT (outside the canonical hierarchy)'
            when admin.fn_tenant_root_organization_id(o.organization_id) is null
              then 'ORPHAN SUBTREE (no reachable tenant root)'
            else 'DESCENDANT' end                                        as topology_class,
       (select count(*) from admin.organization ch
        where ch.parent_organization_id = o.organization_id)             as child_count
from admin.organization o
order by coalesce(admin.fn_tenant_root_organization_id(o.organization_id), 0),
         o.parent_organization_id nulls first,
         o.display_order,
         o.organization_id;


-- ═════════════════════════════════════════════════════════════════════════════
-- Q10 — DISPLAY-ORDER COLLISIONS THAT ALREADY EXIST.                   (output J)
--       If a reparent does not recompute display_order at the destination, this is
--       the shape of what it would produce. Zero rows is the expected answer.
-- ═════════════════════════════════════════════════════════════════════════════
select 'Q10' as q,
       o.parent_organization_id,
       o.display_order,
       count(*)                                                          as rows_sharing_this_order,
       string_agg(o.organization_id::text, ', ' order by o.organization_id) as organization_ids
from admin.organization o
group by o.parent_organization_id, o.display_order
having count(*) > 1
order by o.parent_organization_id nulls first, o.display_order;


-- ═════════════════════════════════════════════════════════════════════════════
-- Q11 — WHO COULD REORDER ANYTHING TODAY.                              (output K)
--
-- ⚠️ THE AUDIT'S CONCRETE FINDING, MEASURED. fn_move_organization_sibling authorizes
--    with fn_has_any_interface_privilege(ARRAY['ORGANIZATIONS'],'UPDATE') in the
--    repository's druthion_test copy — a predicate that asks whether the caller holds
--    the privilege in ANY organization and then lets them reorder ANY organization by
--    id, in any tenant. This counts how many active users that would be, WITHOUT
--    naming them: a number, not a list.
--
--    If Q2 shows the live admin body uses a different predicate, this count is
--    irrelevant and the audit's finding is withdrawn. Read Q2 first.
-- ═════════════════════════════════════════════════════════════════════════════
select 'Q11' as q,
       count(*) filter (where holds_update)                              as users_holding_organizations_update_somewhere,
       count(*)                                                          as active_users_examined
from (
  select au.user_id,
         exists (
           select 1
           from admin.user_role ur
           join admin.fn_effective_interface_privileges(au.user_id, ur.organization_id) fp on true
           join admin.application_interface i on i.interface_id = fp.interface_id
           join admin.privilege pv on pv.privilege_id = fp.privilege_id
           where ur.user_id = au.user_id and ur.status = true
             and i.interface_code = 'ORGANIZATIONS'
             and pv.privilege_code = 'UPDATE'
         ) as holds_update
  from admin.app_user au
  where au.status = true
) s;
