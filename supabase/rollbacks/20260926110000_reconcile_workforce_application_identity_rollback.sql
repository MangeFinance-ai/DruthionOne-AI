-- Rollback for 20260926110000_reconcile_workforce_application_identity.sql.
--
-- ============================================================================
-- ⚠️ READ THIS BEFORE RUNNING IT — IT NEEDS ONE EDIT AND REFUSES WITHOUT IT
-- ============================================================================
-- The forward migration renames whatever code the Workforce application carried
-- to `WFO`. It does not record the old value anywhere: `application` has no
-- history table, and inventing one inside a rollback would be a schema change
-- disguised as a teardown.
--
-- So this file cannot know what to rename it back to. It will not guess —
-- `WFO00001` is what the live database is believed to hold, but a database
-- where somebody typed `WFO0001` would be silently given the wrong identity by
-- a hardcoded default, and the symptom (empty Workforce sidebar) is the exact
-- symptom the forward migration exists to fix.
--
--     👉 EDIT THE ONE MARKED LINE BELOW to the code this database had before,
--        then run the file. Until you do, it refuses and changes nothing.
--
-- ⚠️ AND CONSIDER NOT RUNNING IT AT ALL. Rolling this back re-breaks Workforce
--    navigation: `wfo-navigation.service.ts` matches `application_code === 'WFO'`
--    and returns an empty sidebar for anything else. The only reason to undo
--    this is that the rename hit the wrong row — in which case the fix is to
--    rename that row back AND rename the right one forward, not this file alone.

begin;

do $$
declare
  -- 👇 EDIT THIS. The code the Workforce application carried before the rename.
  v_previous_code constant text := '<SET ME>';
  v_route         constant text := '/wfo';
  v_target_id     bigint;
  v_holder_id     bigint;
begin
  -- ⚠️ THE GUARD IS A SHAPE TEST, NOT A COMPARISON WITH THE PLACEHOLDER.
  --    Somebody editing this file is likely to find-and-replace `<SET ME>`
  --    everywhere it appears, including inside the guard — which would make a
  --    literal `v_previous_code = '<SET ME>'` check reject the very value they
  --    just supplied. An application_code is upper-case, alphanumeric and at
  --    least two characters; the placeholder is none of those.
  if v_previous_code is null or v_previous_code !~ '^[A-Z0-9_]{2,}$' then
    raise exception
      'This rollback needs the previous application_code (upper-case, alphanumeric). Edit v_previous_code in supabase/rollbacks/20260926110000_reconcile_workforce_application_identity_rollback.sql (the live value is believed to be WFO00001 — confirm it before trusting it). Nothing was changed.';
  end if;

  select application_id into v_target_id
  from admin.application
  where application_code = 'WFO';

  if v_target_id is null then
    raise notice 'No application carries the code WFO. Nothing to roll back.';
    return;
  end if;

  select application_id into v_holder_id
  from admin.application
  where application_code = v_previous_code and application_id <> v_target_id;

  if v_holder_id is not null then
    raise exception
      'Cannot rename WFO back to %: application_id % already holds that code. Nothing was changed.',
      v_previous_code, v_holder_id;
  end if;

  if not exists (select 1 from admin.application where application_id = v_target_id and route = v_route) then
    raise exception
      'The application carrying WFO is not at %; this is not the row the forward migration renamed. Nothing was changed.',
      v_route;
  end if;

  update admin.application
  set application_code = v_previous_code,
      updated_at = now()
  where application_id = v_target_id;

  raise warning 'Workforce application id % renamed back to %. Its sidebar is now empty again — wfo-navigation.service.ts matches the literal WFO.', v_target_id, v_previous_code;
end $$;

commit;

notify pgrst, 'reload schema';
