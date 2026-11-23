# Druthion One — operator runbook

Manual, guarded procedures that are deliberately **not** exposed through the app or any API.
Run these by hand against the confirmed `druthion_test` schema (`supabase db query --linked "<sql>"`
or the SQL editor), never automated.

## Clean-environment reset to provider root (operator-only)

**Status: designed, guarded, NOT run.** Reduces the platform to only the provider organization and
`admin@druthion.com`, for after persona testing finishes. Plan: `docs/ROOT-RESET-PLAN.md`. Script:
`supabase/RESET-TO-PROVIDER-ROOT.sql` — defaults to a dry-run preview; requires editing one constant
to an exact confirmation phrase to actually delete anything, and requires `20260930357000` to be
live first.

## Reopen bootstrap (operator-only)

Requires migration `20260908230000_bootstrap_org_choice_and_setup_token.sql` to be live first
(adds `druthion_test.installation_state`). Do not run before that migration is applied — the
table won't exist yet.

```sql
update druthion_test.installation_state
set setup_completed = false, completed_at = null, completed_by_user_id = null;
```

There is no UI or edge-function path that does this. It is intentionally SQL-only.

## Test reset: single user, by exact email

Scoped to exactly one `app_user` row, matched by exact email. Stops (raises an exception,
writes nothing) if the match isn't exactly one row. Never touches `auth.users`, other users,
organizations, roles, or role-interface grants.

**Status: prepared, not executed.** See the conversation this was written from for why —
in short, the account being targeted (`havisharma@druthion.com`) is currently the platform's
only System Administrator, and the app still authenticates through Supabase Auth rather than
a custom backend, so deleting it now would need explicit, standalone confirmation and (per the
"reopen bootstrap" note above) migration `20260908230000` live first, or the deletion would
immediately reopen unrestricted registration.

```sql
begin;

-- Guard: resolve exactly one match, or abort.
do $$
declare v_count int;
begin
  select count(*) into v_count from druthion_test.app_user where email = 'havisharma@druthion.com';
  if v_count <> 1 then
    raise exception 'Expected exactly one matching app_user for havisharma@druthion.com, found %', v_count;
  end if;
end $$;

-- Recovery snapshot -- run and save this output BEFORE the delete, every time.
select * from druthion_test.app_user where email = 'havisharma@druthion.com';
select * from druthion_test.user_role where user_id = (select user_id from druthion_test.app_user where email = 'havisharma@druthion.com');

-- The delete. druthion_test.user_role cascades (fk_user_role_user ... ON DELETE CASCADE).
-- druthion_test.impersonation_audit and druthion_test.password_admin_audit both reference this
-- user_id with ON DELETE SET NULL -- those audit rows survive, just with a null actor/target.
-- auth.users is never touched here.
delete from druthion_test.app_user where email = 'havisharma@druthion.com';

commit;
```

FK dependencies verified against the live schema before writing this (2026-09-08):

| Referencing table | Constraint | On delete |
|---|---|---|
| `druthion_test.user_role` | `fk_user_role_user` | CASCADE |
| `druthion_test.impersonation_audit` (initiator) | `impersonation_audit_initiator_user_id_fkey` | SET NULL |
| `druthion_test.impersonation_audit` (target) | `impersonation_audit_target_user_id_fkey` | SET NULL |
| `druthion_test.password_admin_audit` (actor) | `password_admin_audit_actor_user_id_fkey` | SET NULL |
| `druthion_test.password_admin_audit` (target) | `password_admin_audit_target_user_id_fkey` | SET NULL |
| `druthion_test.installation_state` (completed_by) | `installation_state_completed_by_user_id_fkey` | SET NULL |

At the time this was written, `havisharma@druthion.com` (`user_id=2`) held all 38 `user_role`
rows in the system (role_id 1 / ADMIN, across both organizations) and was referenced by 3
`password_admin_audit` rows and 8 `impersonation_audit` rows.

**2026-09-09 update:** a first real attempt at this delete failed with `23503` — the FK from
`installation_state.completed_by_user_id` back to `app_user` had no `ON DELETE` behavior, so it
blocked deleting the very user it recorded as having completed setup. Fixed in migration
`20260909000000_installation_state_fk_set_null.sql` (now `ON DELETE SET NULL`, matching every
other "who did this" reference in this schema). The failed attempt rolled back cleanly on its
own — nothing was lost. The delete statement above is safe to run again now.
