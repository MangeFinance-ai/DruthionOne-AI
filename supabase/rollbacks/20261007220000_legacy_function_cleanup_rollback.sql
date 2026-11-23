-- Rollback for 20261007220000_legacy_function_cleanup.sql: replays the archived definitions (functions, the two replaced functions' previous bodies, and the app_user triggers) and their ACLs.
-- Requires the archive rows written by the forward migration; it refuses to run without them. Run AFTER the rollbacks of the later stages (they need these functions and admin.app_user).
begin;

do $pre$ begin
  if not exists (select 1 from app_audit.legacy_object_archive where migration = '20261007220000') then
    raise exception 'No archive rows for 20261007220000: nothing to restore. Nothing was changed.';
  end if;
  if to_regclass('admin.app_user') is null then
    raise exception 'admin.app_user is not present (it is quarantined or dropped); roll back the later stages first. Nothing was changed.';
  end if;
end $pre$;

-- The archived functions call one another (some are LANGUAGE sql, whose bodies are checked at CREATE time): create them in any order.
set local check_function_bodies = off;

do $restore$
declare r record; g record;
begin
  -- functions first: the replaced ones go back to their previous bodies, the dropped ones are re-created. Dropped functions may call one another; plpgsql bodies are not resolved at CREATE time.
  for r in select * from app_audit.legacy_object_archive where migration = '20261007220000' and kind in ('function_replaced', 'function') order by archive_id loop
    execute r.definition;
    if r.kind = 'function' then
      execute format('revoke all on function %s from public, anon, authenticated, service_role', r.identity);   -- undo the schema's default grants before replaying the archived ACL
      for g in select * from jsonb_to_recordset(r.acl) as x(grantee text, privilege text) loop
        execute format('grant execute on function %s to %s', r.identity, g.grantee);   -- 'public' replays PUBLIC; every other grantee is a role name
      end loop;
    end if;
  end loop;
  -- then the policies (the numeric validators exist again)
  for r in select * from app_audit.legacy_object_archive where migration = '20261007220000' and kind = 'policy_replaced' order by archive_id loop
    execute r.definition;
  end loop;
  for r in select * from app_audit.legacy_object_archive where migration = '20261007220000' and kind = 'policy' order by archive_id loop
    execute format('drop policy if exists %s on %s', split_part(r.identity, ' on ', 1), split_part(r.identity, ' on ', 2));
    execute r.definition;
  end loop;
  -- then the triggers
  for r in select * from app_audit.legacy_object_archive where migration = '20261007220000' and kind = 'trigger' order by archive_id loop
    execute 'drop trigger if exists ' || split_part(r.identity, ' on ', 1) || ' on ' || split_part(r.identity, ' on ', 2);
    execute r.definition;
  end loop;
  delete from app_audit.legacy_object_archive where migration = '20261007220000';
end $restore$;

do $tidy$ begin
  if not exists (select 1 from app_audit.legacy_object_archive) then drop table app_audit.legacy_object_archive; end if;
end $tidy$;

commit;
notify pgrst, 'reload schema';
