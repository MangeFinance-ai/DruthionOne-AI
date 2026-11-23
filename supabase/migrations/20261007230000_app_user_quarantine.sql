-- Druthion One -- STAGE 9 of the admin.app_user decommissioning: QUARANTINE. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
-- admin.app_user is renamed to admin.app_user_quarantine_20261007 and every grant on it is removed. Nothing in the platform reads it any more (stages 5-8), so this changes no behaviour -- and
-- if something DID still name it, it would now fail loudly here, while the data is still intact and the rename is one statement from being undone. That is the whole point of the stage:
-- it is the last cheap, fully reversible proof that the table is dead, taken before the irreversible drop (supabase/pending/20261007250000_drop_app_user.sql).
--
-- NO DATA IS COPIED, CHANGED OR DELETED. Row security stays enabled with no policy, so no role except the table owner can read it.
begin;

do $pre$
declare v text;
begin
  if to_regclass('admin.app_user') is null then raise exception 'admin.app_user does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.app_user_quarantine_20261007') is not null then raise exception 'The quarantine table already exists. Nothing was changed.'; end if;
  if to_regclass('app_audit.legacy_object_archive') is null then raise exception '20261007230000 requires 20261007220000. Nothing was changed.'; end if;

  select string_agg(c.conrelid::regclass::text || '.' || c.conname, ', ') into v
    from pg_constraint c where c.contype = 'f' and c.confrelid = 'admin.app_user'::regclass and c.conrelid <> 'admin.app_user'::regclass;
  if v is not null then raise exception 'Foreign keys still reference admin.app_user: %. Nothing was changed.', v; end if;

  select string_agg(distinct p.oid::regprocedure::text, ', ') into v
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname in ('admin', 'wfo', 'mfin', 'public', 'app_audit')
      and regexp_replace(regexp_replace(p.prosrc, '--[^\n]*', '', 'g'), '/\*.*?\*/', '', 'g') ~ '\yapp_user\y';
  if v is not null then raise exception 'Functions still reference admin.app_user: %. Nothing was changed.', v; end if;

  select string_agg(schemaname || '.' || tablename || ' ' || policyname, ', ') into v
    from pg_policies where coalesce(qual, '') || coalesce(with_check, '') ~ '\yapp_user\y' and not (schemaname = 'admin' and tablename = 'app_user');
  if v is not null then raise exception 'Policies still reference admin.app_user: %. Nothing was changed.', v; end if;

  select string_agg(schemaname || '.' || viewname, ', ') into v from pg_views where schemaname in ('admin', 'wfo', 'mfin', 'public', 'app_audit') and definition ~ '\yapp_user\y';
  if v is not null then raise exception 'Views still reference admin.app_user: %. Nothing was changed.', v; end if;
end $pre$;

insert into app_audit.legacy_object_archive (migration, kind, identity, definition, acl)
select '20261007230000', 'table_acl', 'admin.app_user', 'ACL of admin.app_user before quarantine',
       (select coalesce(jsonb_agg(jsonb_build_object('grantee', case when a.grantee = 0 then 'public' else a.grantee::regrole::text end, 'privilege', a.privilege_type)), '[]'::jsonb)
          from aclexplode(c.relacl) a)
from pg_class c where c.oid = 'admin.app_user'::regclass;

alter table admin.app_user rename to app_user_quarantine_20261007;
alter table admin.app_user_quarantine_20261007 enable row level security;
revoke all on admin.app_user_quarantine_20261007 from public, anon, authenticated, service_role;
comment on table admin.app_user_quarantine_20261007 is
  'QUARANTINED 20261007230000: the retired app_user profile table. No code reads it. Kept only so the stage is reversible; dropped by supabase/pending/20261007250000_drop_app_user.sql after approval.';

commit;
notify pgrst, 'reload schema';
