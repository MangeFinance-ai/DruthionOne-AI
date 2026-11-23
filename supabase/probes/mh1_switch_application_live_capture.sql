-- ═══════════════════════════════════════════════════════════════════════════════
-- READ-ONLY CAPTURE — admin.fn_switch_application, for M-H1
--
-- Run in the Supabase SQL editor. Writes nothing, locks nothing beyond ACCESS SHARE.
--
-- ⚠️ THE ONE THING M-H1 CANNOT PROVE FROM THE REPOSITORY. The migration pins the
--    pre-image at 307a1779bc09 — the hash of the admin-schema body in
--    seeds/schema_admin_tables_creation.sql, which is the relocated-routines dump.
--    That same file's onboarding body hash-matched live exactly, so it is good
--    evidence, not proof. If live differs, the migration's PREFLIGHT P0 REFUSES and
--    nothing is changed — but running this first turns a refused deploy into a
--    reviewed one.
-- ═══════════════════════════════════════════════════════════════════════════════
select 'MH1' as q,
       p.oid::regprocedure::text                                     as signature,
       pg_get_userbyid(p.proowner)                                   as owner,
       case when p.prosecdef then 'SECURITY DEFINER' else 'SECURITY INVOKER' end as security,
       p.provolatile::text                                           as volatility,
       p.prorettype::regtype::text                                   as returns,
       coalesce(array_to_string(p.proconfig, ','), '(unpinned)')      as search_path,
       coalesce(array_to_string(p.proacl, ' '), '(NULL = PUBLIC EXECUTE)') as acl,
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) as def_hash,
       case when left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12) = '307a1779bc09'
            then 'MATCHES the reviewed pre-image — M-H1 will apply'
            else 'DIFFERS from the reviewed pre-image 307a1779bc09 — M-H1 will refuse at P0; re-review against this body' end as verdict,
       pg_get_functiondef(p.oid)                                     as definition
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.proname = 'fn_switch_application';
