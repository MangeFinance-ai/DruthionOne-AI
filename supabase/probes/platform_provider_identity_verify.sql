-- ═══════════════════════════════════════════════════════════════════════════════
-- M-A verification — trusted platform provider identity. READ ONLY.
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- Verifies supabase/migrations/20260927200000_platform_provider_identity.sql.
--
-- Creates nothing. Changes nothing. Every statement in SECTION 1 reads a system
-- catalog or counts rows; the whole thing is wrapped in BEGIN … ROLLBACK so that
-- even a mistake cannot commit. Safe to paste into the Supabase SQL Editor.
--
-- ⚠️ ONE RESULT SET, DELIBERATELY. The Supabase SQL Editor displays only the LAST
--    result set of a multi-statement script. A probe written as twelve SELECTs shows
--    you one answer and silently discards eleven. Every check below is a row in a
--    single UNION ALL, which is why it reads as one long CTE rather than as twelve
--    readable queries.
--
-- ⚠️ NO psql META-COMMANDS. `\pset` does not exist in the SQL Editor. The verdict is
--    a column instead, so the output is still greppable when run through psql:
--    a line beginning `FAIL` is a failure either way.
--
-- Output columns:  seq | verdict | check | expected | actual
--   PASS  the check decided, and the answer is the intended one
--   FAIL  the check decided, and the answer is wrong
--   INFO  the check could not decide, or is reporting a value rather than judging it
--         ⚠️ INFO IS NOT PASS. "We could not tell" and "it is fine" are different
--            answers and only one of them should let a deployment through.
--
-- USAGE
--   Supabase SQL Editor: paste SECTION 1 (or the whole file — SECTION 2 is inert).
--   psql:                psql "$DATABASE_URL" -f supabase/probes/platform_provider_identity_verify.sql
--
-- Prints no credential, no token and no email address. Object names and counts only.

-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 1 — live-safe verification.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ⚠️ READ ONLY IS ALSO ENFORCED, NOT JUST INTENDED. If any statement below were ever
--    edited into a write, this aborts it rather than trusting the comment above.
set local transaction read only;

with

-- ── resolved objects ─────────────────────────────────────────────────────────
obj as (
  select to_regclass('admin.platform_provider')                    as tbl_oid,
         to_regprocedure('admin.fn_provider_organization_id()')    as fn_oid
),

-- ── the organization the CURRENT string identity resolves to ─────────────────
-- ⚠️ COMPUTED INDEPENDENTLY OF THE NEW TABLE. This repeats the predicate that the six
--    live authorization occurrences use. If it agreed with platform_provider only
--    because it read platform_provider, it would prove nothing.
string_identity as (
  select count(*)            as match_count,
         min(organization_id) as organization_id
  from admin.organization
  where organization_code = 'DRUTHION_PLATFORM'
    and parent_organization_id is null
    and status = true
),

-- ⚠️ THE NEW OBJECTS ARE READ THROUGH query_to_xml, NOT REFERENCED DIRECTLY, AND THAT
--    IS NOT CLEVERNESS FOR ITS OWN SAKE. PostgreSQL resolves relation and function
--    names at PARSE time. A plain `select count(*) from admin.platform_provider`,
--    however carefully guarded by `where to_regclass(...) is not null`, makes this
--    entire probe fail with "relation does not exist" on a database where M-A is not
--    applied -- which is precisely the case the probe most needs to REPORT rather than
--    crash on. This was measured, not predicted: the first draft did exactly that.
--
--    query_to_xml() takes its query as a string, so the name is resolved at RUN time,
--    and CASE short-circuits before it is ever called. The '<e>' wrapper makes a
--    zero-row result parse as valid XML instead of raising "Document is empty".
live as (
  select
    case when o.tbl_oid is null then null else
      (xpath('/e/row/c/text()', ('<e>' || query_to_xml(
        'select count(*) as c from admin.platform_provider', false, true, '')::text || '</e>')::xml))[1]::text::bigint
    end as row_count,
    case when o.tbl_oid is null then null else
      (xpath('/e/row/c/text()', ('<e>' || query_to_xml(
        'select organization_id as c from admin.platform_provider where singleton', false, true, '')::text || '</e>')::xml))[1]::text::bigint
    end as organization_id,
    case when o.fn_oid is null then null else
      (xpath('/e/row/c/text()', ('<e>' || query_to_xml(
        'select admin.fn_provider_organization_id() as c', false, true, '')::text || '</e>')::xml))[1]::text::bigint
    end as resolver_organization_id
  from obj o
),

-- ── the six authority functions whose behaviour M-A must not have changed ────
authority(signature, fn_oid) as (
  values ('admin.fn_user_holds_admin_role(bigint)',                 to_regprocedure('admin.fn_user_holds_admin_role(bigint)')),
         ('admin.fn_is_confirmed_administrator()',                  to_regprocedure('admin.fn_is_confirmed_administrator()')),
         ('admin.fn_is_confirmed_administrator_in_org(bigint)',     to_regprocedure('admin.fn_is_confirmed_administrator_in_org(bigint)')),
         ('admin.fn_effective_interface_privileges(bigint,bigint)', to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)')),
         ('admin.fn_platform_root_organization_picker()',           to_regprocedure('admin.fn_platform_root_organization_picker()')),
         ('admin.fn_can_access_organization(bigint)',               to_regprocedure('admin.fn_can_access_organization(bigint)'))
),

-- Occurrences of the editable business code inside those six bodies. The D2-00b
-- measurement was SIX occurrences across FOUR of them. M-A rewires none, so this
-- number must be unchanged: it is the standalone, no-baseline-required evidence
-- that M-A left authorization behaviour alone.
-- ⚠️ TWO DIFFERENT MEASUREMENTS, AND ONLY ONE OF THEM IS SECURITY. Raw text counts
--    comments and error messages; live carried 13 of those for 8 real predicates, which
--    is why an occurrence-counting check refused a correct M-E. exec_predicates strips
--    comments and then matches the predicate SHAPE, so prose cannot inflate it and prose
--    cannot be edited to deflate it either.
code_occurrences as (
  select coalesce(sum((length(p.prosrc) - length(replace(p.prosrc, 'DRUTHION_PLATFORM', '')))
                      / length('DRUTHION_PLATFORM')), 0)::int as n
  from authority a join pg_proc p on p.oid = a.fn_oid
),
exec_predicates as (
  select coalesce(sum((select count(*) from regexp_matches(
            regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                           '--[^' || chr(10) || ']*', ' ', 'g'),
            '\morganization_code\M\s*=\s*''DRUTHION_PLATFORM''', 'g'))), 0)::int as n
  from pg_proc p join pg_namespace n2 on n2.oid = p.pronamespace
  where n2.nspname = 'admin' and p.prokind = 'f'
),

-- ── rollback-safety: does anything yet consume either new object? ────────────
-- ⚠️ THE SAME THREE SCANS THE ROLLBACK RUNS, so "the rollback would be refused" and
--    "this probe reports a consumer" can never disagree. Catalog dependencies alone
--    are not enough: every function on this database has a dollar-quoted body, for
--    which PostgreSQL records NO dependency edge at all.
consumers as (
  select count(*)::int as n from (
    -- (a) catalog dependencies on the function
    select 1
    from pg_depend d, obj
    where d.refclassid = 'pg_proc'::regclass
      and d.refobjid   = obj.fn_oid
      and not (d.classid = 'pg_proc'::regclass and d.objid = obj.fn_oid)

    union all
    -- (b) routine bodies mentioning either object, excluding the resolver itself
    select 1
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace, obj
    where p.oid is distinct from obj.fn_oid
      and n.nspname not in ('pg_catalog', 'information_schema')
      and p.prosrc ~* '\y(platform_provider|fn_provider_organization_id)\y'

    union all
    -- (c) view and materialized-view definitions
    select 1 from pg_views
    where schemaname not in ('pg_catalog', 'information_schema')
      and definition ~* '\y(platform_provider|fn_provider_organization_id)\y'
    union all
    select 1 from pg_matviews
    where schemaname not in ('pg_catalog', 'information_schema')
      and definition ~* '\y(platform_provider|fn_provider_organization_id)\y'

    union all
    -- (d) RLS policy expressions
    select 1 from pg_policies
    where coalesce(qual, '')       ~* '\y(platform_provider|fn_provider_organization_id)\y'
       or coalesce(with_check, '') ~* '\y(platform_provider|fn_provider_organization_id)\y'
  ) s
),

fk as (
  select con.conname,
         pg_get_constraintdef(con.oid) as def
  from pg_constraint con, obj
  where con.conrelid = obj.tbl_oid and con.contype = 'f'
),

checks(seq, check_name, expected, actual) as (

-- ══ A. the objects exist, and nothing else squats on their names ═════════════
            select  1, 'admin.platform_provider exists',
                       'yes',
                       case when (select tbl_oid from obj) is not null then 'yes' else 'NO' end

  union all select  2, 'admin.fn_provider_organization_id() exists',
                       'yes',
                       case when (select fn_oid from obj) is not null then 'yes' else 'NO' end

  union all select  3, 'Exactly one routine named fn_provider_organization_id (no overloads)',
                       '1',
                       (select count(*)::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                        where n.nspname = 'admin' and p.proname = 'fn_provider_organization_id')

-- ══ B. AT MOST ONE PROVIDER, ENFORCED STRUCTURALLY ═══════════════════════════
  union all select  4, 'admin.platform_provider holds exactly one row',
                       '1',
                       coalesce((select row_count::text from live), 'n/a')

  union all select  5, 'Singleton enforced by PRIMARY KEY (singleton), not by a trigger',
                       'PRIMARY KEY (singleton)',
                       coalesce((select pg_get_constraintdef(con.oid)
                                 from pg_constraint con, obj
                                 where con.conrelid = obj.tbl_oid and con.contype = 'p'), 'n/a')

  union all select  6, 'CHECK (singleton) present, so the only legal key value is true',
                       'present',
                       coalesce((select 'present' from pg_constraint con, obj
                                 where con.conrelid = obj.tbl_oid
                                   and con.contype = 'c'
                                   and con.conname = 'platform_provider_singleton'),
                                case when (select tbl_oid from obj) is null then 'n/a' else 'ABSENT' end)

  union all select  7, 'No trigger is relied on for the singleton guarantee',
                       '0 triggers',
                       case when (select tbl_oid from obj) is null then 'n/a' else
                         (select count(*)::text || ' triggers'
                            from pg_trigger t, obj
                            where t.tgrelid = obj.tbl_oid and not t.tgisinternal) end

-- ══ C. IDENTITY IS organization_id, NOT organization_code ════════════════════
-- ⚠️ THIS IS THE WHOLE POINT OF THE SLICE. Check 8 is the structural proof that a
--    business-code edit cannot move provider identity: the table has no column that
--    could carry a code, so there is nothing for a rename to change. Checks 9–10
--    prove the designated organization agrees with today's string match, and check 11
--    proves that agreement is unambiguous.
  union all select  8, 'platform_provider columns (no organization_code anywhere)',
                       'designated_at, organization_id, singleton',
                       coalesce((select string_agg(a.attname, ', ' order by a.attname)
                                 from pg_attribute a, obj
                                 where a.attrelid = obj.tbl_oid and a.attnum > 0 and not a.attisdropped), 'n/a')

  union all select  9, 'Exactly one active root organization carries code DRUTHION_PLATFORM',
                       '1',
                       (select match_count::text from string_identity)

  union all select 10, 'Resolver returns the SAME organization as today''s string match',
                       'same',
                       case
                         when (select fn_oid from obj) is null then 'n/a'
                         when (select organization_id from string_identity) is null then 'n/a — string match resolves to nothing'
                         when (select resolver_organization_id from live)
                              is not distinct from (select organization_id from string_identity) then 'same'
                         else 'DIFFERENT — resolver=' || coalesce((select resolver_organization_id from live)::text, 'null')
                              || ' string=' || (select organization_id from string_identity)::text
                       end

  union all select 11, 'Designated organization is an active root (parent IS NULL, status true)',
                       'yes',
                       coalesce((select case when o.parent_organization_id is null and o.status
                                             then 'yes' else 'NO' end
                                 from admin.organization o
                                 where o.organization_id = (select organization_id from live)), 'n/a')

  union all select 12, 'No other organization could be mistaken for the provider by case or spacing',
                       '0 near-matches',
                       (select count(*)::text || ' near-matches'
                        from admin.organization o
                        where upper(btrim(o.organization_code)) = 'DRUTHION_PLATFORM'
                          and o.organization_code <> 'DRUTHION_PLATFORM')

  union all select 13, 'FK to admin.organization is ON DELETE RESTRICT (never CASCADE)',
                       'ON DELETE RESTRICT',
                       coalesce((select case when def like '%ON DELETE RESTRICT%' then 'ON DELETE RESTRICT'
                                             when def like '%ON DELETE CASCADE%'  then 'ON DELETE CASCADE — WRONG'
                                             else 'no ON DELETE clause — defaults to NO ACTION' end
                                 from fk), 'n/a')

-- ══ D. NO CLIENT ROLE CAN REACH EITHER OBJECT ════════════════════════════════
  union all select 14, 'Row level security is enabled on admin.platform_provider',
                       'enabled',
                       coalesce((select case when c.relrowsecurity then 'enabled' else 'DISABLED' end
                                 from pg_class c, obj where c.oid = obj.tbl_oid), 'n/a')

  union all select 15, 'Zero policies on admin.platform_provider (enabled + none = deny all)',
                       '0',
                       case when (select tbl_oid from obj) is null then 'n/a' else
                         (select count(*)::text from pg_policies
                           where schemaname = 'admin' and tablename = 'platform_provider') end

  union all select 16, 'authenticated holds NO privilege on admin.platform_provider',
                       'none',
                       case when (select tbl_oid from obj) is null then 'n/a'
                            when has_table_privilege('authenticated','admin.platform_provider','SELECT')
                              or has_table_privilege('authenticated','admin.platform_provider','INSERT')
                              or has_table_privilege('authenticated','admin.platform_provider','UPDATE')
                              or has_table_privilege('authenticated','admin.platform_provider','DELETE')
                            then 'HOLDS A PRIVILEGE' else 'none' end

  union all select 17, 'anon holds NO privilege on admin.platform_provider',
                       'none',
                       case when (select tbl_oid from obj) is null then 'n/a'
                            when has_table_privilege('anon','admin.platform_provider','SELECT')
                              or has_table_privilege('anon','admin.platform_provider','INSERT')
                              or has_table_privilege('anon','admin.platform_provider','UPDATE')
                              or has_table_privilege('anon','admin.platform_provider','DELETE')
                            then 'HOLDS A PRIVILEGE' else 'none' end

-- ⚠️ PUBLIC IS CHECKED SEPARATELY AND IS NOT REDUNDANT. A privilege held via PUBLIC
--    is held by every role, including future ones, and does not show up as a grant to
--    any named role.
  union all select 18, 'PUBLIC holds NO privilege on admin.platform_provider',
                       'none',
                       case when (select tbl_oid from obj) is null then 'n/a'
                            when has_table_privilege('public','admin.platform_provider','SELECT')
                              or has_table_privilege('public','admin.platform_provider','INSERT')
                              or has_table_privilege('public','admin.platform_provider','UPDATE')
                              or has_table_privilege('public','admin.platform_provider','DELETE')
                            then 'HOLDS A PRIVILEGE' else 'none' end

-- ⚠️ CHECK 19 CAUGHT A REAL DEFECT ON THE LIVE DATABASE AND MUST STAY STRICT.
--    20260927200000 intended service_role to hold nothing, issued no GRANT, and asserted
--    only anon/authenticated/PUBLIC -- so it passed while service_role in fact held full
--    DML. The cause is schema-level default privileges
--    (`postgres / tables in schema admin -> {service_role=arwdDxtm/postgres}`), which
--    apply at CREATE time with no GRANT statement anywhere.
--    **On this database, "no GRANT was issued" is not evidence that a role holds nothing.**
--    Corrected by 20260927200100_platform_provider_acl_correction.sql.
--
--    ⚠️ ALL EIGHT PRIVILEGE TYPES ARE CHECKED, NOT JUST THE FOUR DML ONES. TRUNCATE,
--       REFERENCES, TRIGGER and MAINTAIN are exactly what a four-privilege check would
--       have left behind. MAINTAIN exists only on PostgreSQL 17+ and
--       has_table_privilege raises on an unrecognised type, so it is gated on
--       server_version_num — the live ACL string `arwdDxtm` carries 'm', so the live
--       server is 17 or later.
  union all select 19, 'service_role holds NO privilege either (departs from the app_audit precedent, deliberately)',
                       'none',
                       case when (select tbl_oid from obj) is null then 'n/a'
                            when not exists (select 1 from pg_roles where rolname = 'service_role') then 'n/a — role absent'
                            when exists (
                              select 1 from unnest(
                                case when current_setting('server_version_num')::int >= 170000
                                     then array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']
                                     else array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']
                                end) pr
                              where has_table_privilege('service_role','admin.platform_provider', pr))
                            then 'HOLDS A PRIVILEGE: ' || (
                              select string_agg(pr, ',') from unnest(
                                case when current_setting('server_version_num')::int >= 170000
                                     then array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']
                                     else array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']
                                end) pr
                              where has_table_privilege('service_role','admin.platform_provider', pr))
                            else 'none' end

-- ⚠️ service_role IS IN THIS CHECK FOR THE SAME REASON IT IS IN CHECK 19.
--    The schema's default FUNCTION privileges (`{service_role=X/postgres}`) granted
--    EXECUTE at CREATE time, and 20260927200000's revokes named only public, anon and
--    authenticated. Reproduced on a fixture carrying the same default ACLs: the resolver
--    came out as `postgres=X/postgres service_role=X/postgres`. Also corrected by
--    20260927200100.
  union all select 20, 'EXECUTE on the resolver is held by none of authenticated, anon, PUBLIC or service_role',
                       'none',
                       case when (select fn_oid from obj) is null then 'n/a'
                            when has_function_privilege('authenticated', (select fn_oid from obj), 'EXECUTE') then 'authenticated CAN EXECUTE'
                            when has_function_privilege('anon',          (select fn_oid from obj), 'EXECUTE') then 'anon CAN EXECUTE'
                            when has_function_privilege('public',        (select fn_oid from obj), 'EXECUTE') then 'PUBLIC CAN EXECUTE'
                            when exists (select 1 from pg_roles where rolname = 'service_role')
                             and has_function_privilege('service_role',  (select fn_oid from obj), 'EXECUTE') then 'service_role CAN EXECUTE'
                            else 'none' end

  union all select 21, 'Resolver is SECURITY DEFINER with a pinned search_path',
                       'yes',
                       coalesce((select case when p.prosecdef
                                              and p.proconfig is not null
                                              and exists (select 1 from unnest(p.proconfig) cfg where cfg like 'search\_path=%')
                                             then 'yes'
                                        when p.prosecdef then 'SECURITY DEFINER but NO pinned search_path'
                                        else 'NOT SECURITY DEFINER' end
                                 from pg_proc p, obj where p.oid = obj.fn_oid), 'n/a')

  union all select 22, 'Resolver is STABLE (not VOLATILE), so it is safe inside a policy',
                       'stable',
                       coalesce((select case p.provolatile when 's' then 'stable' when 'i' then 'immutable'
                                        else 'VOLATILE' end
                                 from pg_proc p, obj where p.oid = obj.fn_oid), 'n/a')

-- ══ E. BEHAVIOUR NEUTRALITY — M-A rewired nothing ════════════════════════════
  union all select 23, 'All six baselined authority functions still exist',
                       '6',
                       (select count(*)::text from authority a join pg_proc p on p.oid = a.fn_oid)

-- ⚠️ UPDATED BY M-E (20260927200600), AND THE DIRECTION OF THE CHANGE IS THE POINT.
--    D2-00b measured SIX occurrences of the editable business code across four of these
--    functions; M-A consumed none of them and this check expected 6. M-E rewired all six
--    to admin.fn_provider_organization_id(), so the answer is now ZERO and any return to
--    a non-zero value means an authority path went back to trusting an editable field.
  union all select 24, 'Executable provider-code authority predicates anywhere in the schema (M-E rewired all eight)',
                       '0',
                       (select n::text from exec_predicates)

  union all select 33, 'Raw DRUTHION_PLATFORM text occurrences (PROVENANCE ONLY — comments and error messages are expected and must not be edited away)',
                       'reported',
                       (select n::text || ' raw text mention(s) across the reviewed authority bodies; '
                               || (select n::text from exec_predicates) || ' are executable predicates'
                        from code_occurrences)

-- ⚠️ THE OTHER HALF OF THE SAME FACT. Zero literals would also be the answer if a body
--    had been emptied or dropped, so the positive statement is asserted too: exactly the
--    four rewired routines consume the resolver. Comment-stripped, and the resolver is
--    excluded from its own consumer set — its CREATE header names it.
  union all select 31, 'Exactly the fourteen reviewed routines consume fn_provider_organization_id (6 authority + 2 M-F + 1 M-G + 2 M-H + 1 OH-1 + 1 OH-2 + 1 OH-4 = 14)',
                       '14 of 14, 0 unexpected',
                       (select count(*) filter (where c.expected)::text || ' of 14, '
                               || count(*) filter (where not c.expected)::text || ' unexpected'
                               || coalesce(': ' || string_agg(c.sig, ', ') filter (where not c.expected), '')
                        from (select p.oid::regprocedure::text as sig,
                                     p.oid::regprocedure::text in (
                                       'admin.fn_user_holds_admin_role(bigint)',
                                       'admin.fn_is_confirmed_administrator_in_org(bigint)',
                                       'admin.fn_effective_interface_privileges(bigint,bigint)',
                                       'admin.fn_platform_root_organization_picker()',
                                       'admin.fn_assign_access(bigint[],bigint[],bigint)',
                                       'admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)',
                                       -- M-F: structural hierarchy protection, not authority evaluation
                                       'admin.fn_protect_organization_hierarchy()',
                                       'admin.fn_tenant_root_organization_id(bigint)',
                                       -- M-G: canonical tenant creation, not authority evaluation
                                       'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)',
                                       -- M-H: application entitlement, not authority evaluation
                                       'admin.fn_effective_organization_application(bigint,bigint)',
                                       'admin.fn_protect_organization_application_scope()',
                                       -- OH-1: provider-assisted tenant creation. It calls the resolver
                                       -- twice and for two different reasons -- to fail closed before
                                       -- delegating, and to assert that the parent the primitive chose
                                       -- really is the canonical provider. Neither is authority
                                       -- evaluation; the authority check is fn_is_confirmed_administrator.
                                       'admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text)',
                                       -- OH-4: the canonical root closure. Its BEFORE INSERT guard
                                       -- resolves the provider for one reason only -- to name the single
                                       -- organization the root invariant exempts. Structural, not
                                       -- authority evaluation, and never derived from organization_code.
                                       'admin.fn_enforce_organization_root_invariant()',
                                       -- OH-2: tenant descendant creation. It resolves the provider for
                                       -- one reason only -- to REFUSE it as a parent, since a direct
                                       -- child of the provider is a tenant root and belongs to OH-1.
                                       -- Structural, not authority evaluation.
                                       'admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)') as expected
                              from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                              where n.nspname = 'admin' and p.prokind = 'f'
                                and p.proname <> 'fn_provider_organization_id'
                                and regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                                                   '--[^' || chr(10) || ']*', ' ', 'g')
                                    ~ '\mfn_provider_organization_id\M') c)

-- ⚠️ NO LONGER AN AUTHORITY INVARIANT, KEPT AS COMPATIBILITY EVIDENCE. Before M-E a
--    disagreement here meant authority had moved. After M-E the code decides nothing, so
--    this is INFO: it reports whether the frontend's organization_code lookups (untouched
--    by M-E, deferred to M-F) still land on the same organization the marker designates.
  union all select 32, 'Marker and DRUTHION_PLATFORM active root still agree (compatibility only, not authority)',
                       'reported',
                       (select case
                          when m.id is null and c.id is null then 'no marker and no DRUTHION_PLATFORM active root'
                          when m.id is null                  then 'NO MARKER; code root is ' || c.id
                          when c.id is null                  then 'marker is ' || m.id || '; no DRUTHION_PLATFORM active root — the frontend default-context lookups now resolve nothing'
                          when m.id = c.id                   then 'agree on organization_id ' || m.id
                          else 'DISAGREE: marker ' || m.id || ', code root ' || c.id
                               || ' — the frontend default-context lookups diverge from authority' end
                        from (select (select pp.organization_id from admin.platform_provider pp limit 1) as id) m,
                             (select (select o.organization_id from admin.organization o
                                       where o.organization_code = 'DRUTHION_PLATFORM'
                                         and o.parent_organization_id is null
                                         and o.status = true limit 1) as id) c)

-- ⚠️ LINE-ENDING-NORMALISED, MATCHING M-E. These migrations are pasted into the Supabase
--    SQL Editor, where a browser or clipboard may rewrite CRLF to LF in transit; a raw
--    hash would then read as a body change when nothing about the SQL moved. M-E's
--    preflight, its post-conditions and its rollback all use this same expression, and
--    raw and normalised hashes are never mixed. A substantive edit still changes it.
  union all select 25, 'Canonical definition hashes of the six authority functions (CRLF/LF-normalised; record and compare across runs)',
                       'unchanged between runs',
                       coalesce((select string_agg(a.signature || '='
                                   || left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 8),
                                   '  ' order by a.signature)
                                 from authority a join pg_proc p on p.oid = a.fn_oid), 'n/a')

  union all select 26, 'admin.organization was not altered: organization_type CHECK is the pre-M-A definition',
                       'CHECK ((organization_type = ''OPERATING_ENTITY''::text))',
                       coalesce((select pg_get_constraintdef(con.oid)
                                 from pg_constraint con
                                 join pg_class c on c.oid = con.conrelid
                                 join pg_namespace n on n.oid = c.relnamespace
                                 where n.nspname = 'admin' and c.relname = 'organization'
                                   and con.conname = 'organization_organization_type_check'), 'n/a')

  union all select 27, 'admin.organization gained no provider marker column',
                       'no such column',
                       coalesce((select string_agg(column_name, ', ')
                                 from information_schema.columns
                                 where table_schema = 'admin' and table_name = 'organization'
                                   and (column_name ilike '%provider%' or column_name ilike '%is_platform%')), 'no such column')

-- ══ F. ROLLBACK SAFETY ═══════════════════════════════════════════════════════
-- ⚠️ EXPECTED TO BE NON-ZERO SINCE M-E (20260927200600). Four authority routines now
--    consume the resolver, which is precisely why admin.fn_provider_organization_id()
--    can no longer be dropped and why the M-A rollback correctly refuses until M-E has
--    been rolled back first. A return to 0 means the rewire was undone.
  union all select 28, 'Consumers of the resolver or the marker table (M-E made this 6, M-F 8, M-G 9, M-H 11, OH-1 12, OH-2 13; the M-A rollback refuses while it is non-zero)',
                       '14 consumers',
                       case when (select tbl_oid from obj) is null and (select fn_oid from obj) is null
                            then 'n/a — nothing to roll back'
                            else (select n::text || ' consumers' from consumers) end

-- ══ G. TEST THE TEST ═════════════════════════════════════════════════════════
-- ⚠️ A PRIVILEGE CHECK THAT ALWAYS ANSWERS "none" WOULD PASS CHECKS 16–20 ON A
--    DATABASE WHERE EVERY ROLE HAD FULL ACCESS. These two prove the mechanism can
--    return the other answer, on this database, in this session. They are INFO
--    because they report a fact rather than judging M-A.
  union all select 29, 'Counterfactual: has_table_privilege CAN return true (current_user on admin.organization)',
                       'true — proves checks 16-19 can fail',
                       case when has_table_privilege(current_user, 'admin.organization', 'SELECT')
                            then 'true — proves checks 16-19 can fail'
                            else 'false — checks 16-19 are inconclusive in this session' end

  union all select 30, 'Counterfactual: has_function_privilege CAN return true (authenticated on fn_effective_interface_privileges)',
                       'true — proves check 20 can fail',
                       case when to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)') is null then 'n/a'
                            when has_function_privilege('authenticated', 'admin.fn_effective_interface_privileges(bigint,bigint)', 'EXECUTE')
                            then 'true — proves check 20 can fail'
                            else 'false — check 20 is inconclusive in this session' end
)

select c.seq,
       case
         -- checks that report rather than judge
         when c.seq in (25, 29, 30, 32, 33)            then 'INFO'
         when c.actual is null or c.actual like 'n/a%' then 'INFO'
         when c.seq = 12  then case when c.actual = '0 near-matches' then 'PASS' else 'FAIL' end
         when c.seq = 27  then case when c.actual = 'no such column' then 'PASS' else 'FAIL' end
         -- ⚠️ M-E (20260927200600) rewired four authority routines onto the resolver, so
         --    the correct answer here is 4, not 0. Left as an explicit arm rather than
         --    folded into the generic equality so the number stays visible in the file.
         when c.seq = 28  then case when c.actual = '14 consumers'   then 'PASS' else 'FAIL' end
         when c.actual = c.expected                    then 'PASS'
         else 'FAIL'
       end                                             as verdict,
       c.check_name                                    as check,
       c.expected,
       c.actual
from checks c
order by c.seq;

rollback;

-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 2 — ⚠️⚠️  DISPOSABLE DATABASE ONLY.  DO NOT RUN AGAINST SUPABASE.  ⚠️⚠️
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- ⚠️ THIS BLOCK IS COMMENTED OUT AND MUST STAY THAT WAY IN THE REPOSITORY.
--    It is the specification of the counterfactual, kept here so a reviewer can
--    re-prove the claim rather than take a report's word for it.
--
-- ⚠️ WHY "IT ROLLS BACK" IS NOT A REASON TO RUN IT LIVE. The transaction does roll
--    back and no row survives it. But on the live database the UPDATE still takes a row
--    lock on the platform provider organization, still fires
--    trg_protect_organization_hierarchy and whatever audit stamping is attached to
--    admin.organization, and still consumes sequence values that are not returned. More
--    to the point, it renames the one organization every administrator's authority
--    currently depends on. It answers a structural question, and a structural question
--    can be answered on a copy.
--
-- WHAT IT PROVES — the claim the whole slice exists for:
--
--    An organization_code edit does NOT move trusted provider identity, because
--    identity is keyed on organization_id and the code is stored nowhere in
--    admin.platform_provider. Before M-A, the same edit moves platform authority
--    silently.
--
-- ⚠️ THE BYSTANDER MUST BE AN ACTIVE ROOT, AND THAT IS NOT A DETAIL. All six live
--    string-match occurrences are qualified with `parent_organization_id IS NULL AND
--    status = true`. Renaming a CHILD organization to 'DRUTHION_PLATFORM' therefore
--    does not make it the provider -- it makes the string identity resolve to NOTHING,
--    which is a different (and also serious) defect. Only another active root can
--    actually take the identity over. The first draft of this block picked
--    `min(organization_id) where organization_code <> 'DRUTHION_PLATFORM'`, which on
--    the fixture is a child, and would have "passed" while demonstrating the wrong
--    thing. It resolves an active root now, and says so when there isn't one.
--
-- ⚠️ EXPECTED OUTCOME, STATED BEFORE RUNNING. Check 31 is expected to report that the
--    string match MOVED. That is not a failure -- it is the defect being measured. If
--    check 31 reported "unchanged", the counterfactual would be vacuous and check 32
--    would prove nothing.
--
-- HOW TO RUN IT
--   1. Restore a dump into a throwaway PostgreSQL 16 instance.
--   2. Apply 20260927200000_platform_provider_identity.sql there.
--   3. Uncomment everything below and run it there.
--   4. Throw the instance away.
--
-- -- the helper for step (iii). Created and dropped on the disposable instance only.
-- --
-- -- ⚠️ IT CATCHES unique_violation AND check_violation SPECIFICALLY, NOT `when others`.
-- --    `when others` would also swallow a permission error or a typo and report them as
-- --    "rejected, as intended" -- a test that passes for the wrong reason is worse than
-- --    no test at all.
-- create function pg_temp.insert_probe(p_singleton boolean) returns text language plpgsql as $ip$
-- begin
--   insert into admin.platform_provider (organization_id, singleton)
--   values ((select organization_id from admin.organization order by organization_id limit 1), p_singleton);
--   return 'ACCEPTED -- WRONG';
-- exception
--   when unique_violation then return 'rejected (unique_violation)';
--   when check_violation  then return 'rejected (check_violation)';
-- end $ip$;
--
-- begin;
--
-- create temporary table _cf on commit drop as
-- select admin.fn_provider_organization_id()                                  as resolver_before,
--        (select organization_id from admin.organization
--          where organization_code = 'DRUTHION_PLATFORM'
--            and parent_organization_id is null and status = true)            as string_before,
--        (select min(o.organization_id) from admin.organization o
--          where o.organization_code <> 'DRUTHION_PLATFORM'
--            and o.parent_organization_id is null
--            and o.status = true)                                             as bystander_root_id;
--
-- -- (i) rename the provider away from the magic string
-- update admin.organization
--    set organization_code = 'RENAMED_BY_COUNTERFACTUAL'
--  where organization_id = (select resolver_before from _cf);
--
-- -- (ii) rename another ACTIVE ROOT onto the magic string
-- update admin.organization
--    set organization_code = 'DRUTHION_PLATFORM'
--  where organization_id = (select bystander_root_id from _cf);
--
-- select 31 as seq,
--        case when c.bystander_root_id is null
--                  then 'INFO — no second active root on this database; (ii) did nothing'
--             when s.now_id is distinct from c.string_before
--                  then 'PASS (defect reproduced)'
--             else 'VACUOUS — the rename did not take effect; check 32 proves nothing' end as verdict,
--        'String match follows an organization_code edit (the pre-M-A behaviour)' as check,
--        'moves to the bystander root ' || coalesce(c.bystander_root_id::text, '(none)') as expected,
--        'string identity now resolves to ' || coalesce(s.now_id::text, 'nothing')
--          || ', was ' || c.string_before::text as actual
-- from _cf c
-- left join lateral (select organization_id as now_id from admin.organization
--                     where organization_code = 'DRUTHION_PLATFORM'
--                       and parent_organization_id is null and status = true) s on true
-- union all
-- select 32,
--        case when admin.fn_provider_organization_id() = c.resolver_before then 'PASS' else 'FAIL' end,
--        'Trusted provider identity does NOT follow an organization_code edit',
--        'unchanged: ' || c.resolver_before::text,
--        'resolver returns ' || coalesce(admin.fn_provider_organization_id()::text, 'null')
-- from _cf c
-- union all
-- -- (iii) a second row is structurally impossible -- proved by attempting one, both ways
-- select 33,
--        case when pg_temp.insert_probe(true) like 'rejected%' then 'PASS' else 'FAIL' end,
--        'A second row with singleton = true is rejected (primary key)',
--        'rejected (unique_violation)',
--        pg_temp.insert_probe(true)
-- union all
-- select 34,
--        case when pg_temp.insert_probe(false) like 'rejected%' then 'PASS' else 'FAIL' end,
--        'A row with singleton = false is rejected (CHECK), so there is no second legal key',
--        'rejected (check_violation)',
--        pg_temp.insert_probe(false)
-- order by 1;
--
-- rollback;
--
-- drop function pg_temp.insert_probe(boolean);
-- ═══════════════════════════════════════════════════════════════════════════════
