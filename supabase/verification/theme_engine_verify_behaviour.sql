
-- Behavioral verification of system-theme protection.
-- Run AFTER the three theme-engine migrations.
-- All test changes are rolled back at the end.

BEGIN;

ALTER TABLE admin.themes DISABLE ROW LEVEL SECURITY;
SET LOCAL ROLE authenticated;

DO $$
DECLARE
  v_system_theme_code text := 'DTS_CORE_BLACK_DARK';
  v_custom_theme_code text;
  v_custom_org_id bigint;
  v_error text;
BEGIN
  -- Confirm the target system theme exists.
  IF NOT EXISTS (
    SELECT 1
    FROM admin.themes
    WHERE theme_code = v_system_theme_code
      AND is_system = true
  ) THEN
    RAISE EXCEPTION 'FAIL: expected system theme not found';
  END IF;

  -- Find an existing organization-owned theme for the tests.
  SELECT theme_code, organization_id
    INTO v_custom_theme_code, v_custom_org_id
  FROM admin.themes
  WHERE is_system = false
    AND organization_id IS NOT NULL
  LIMIT 1;

  -- TEST 1: Deleting a system theme must be refused by the trigger.
  BEGIN
    DELETE FROM admin.themes
    WHERE theme_code = v_system_theme_code
      AND is_system = true;

    RAISE EXCEPTION 'FAIL: a system theme was deleted';
  EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;

    IF v_error = format(
      'System theme %s cannot be deleted.',
      v_system_theme_code
    ) THEN
      RAISE NOTICE 'PASS: deleting a system theme is refused by the trigger';
    ELSE
      RAISE;
    END IF;
  END;

  -- TEST 2: Renaming a system theme must be refused by the trigger.
  BEGIN
    UPDATE admin.themes
    SET theme_code = theme_code || '_X'
    WHERE theme_code = v_system_theme_code
      AND is_system = true;

    RAISE EXCEPTION 'FAIL: a system theme was renamed';
  EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;

    IF v_error =
      'A theme''s scope (is_system, organization_id) and code cannot be changed.'
    THEN
      RAISE NOTICE 'PASS: renaming a system theme code is refused by the trigger';
    ELSE
      RAISE;
    END IF;
  END;

  -- TEST 3: Assigning an organization to a system theme must be refused.
  IF v_custom_org_id IS NOT NULL THEN
    BEGIN
      UPDATE admin.themes
      SET organization_id = v_custom_org_id
      WHERE theme_code = v_system_theme_code
        AND is_system = true;

      RAISE EXCEPTION 'FAIL: a system theme was re-owned';
    EXCEPTION WHEN check_violation THEN
      GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;

      IF v_error =
        'A theme''s scope (is_system, organization_id) and code cannot be changed.'
      THEN
        RAISE NOTICE 'PASS: giving a system theme an owner is refused by the trigger';
      ELSE
        RAISE;
      END IF;
    END;
  ELSE
    RAISE NOTICE 'SKIPPED: no organization-owned theme available for ownership test';
  END IF;

  -- TEST 4: Promoting an organization theme to a system theme must be refused.
  IF v_custom_theme_code IS NOT NULL THEN
    BEGIN
      UPDATE admin.themes
      SET is_system = true,
          organization_id = NULL
      WHERE theme_code = v_custom_theme_code
        AND is_system = false;

      RAISE EXCEPTION 'FAIL: an organization theme was promoted to a system theme';
    EXCEPTION WHEN check_violation THEN
      GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;

      IF v_error =
        'A theme''s scope (is_system, organization_id) and code cannot be changed.'
      THEN
        RAISE NOTICE 'PASS: promoting an organization theme is refused by the trigger';
      ELSE
        RAISE;
      END IF;
    END;
  ELSE
    RAISE NOTICE 'SKIPPED: no organization-owned theme available for promotion test';
  END IF;

  -- TEST 5: An ordinary color edit must not be blocked by the guard.
  UPDATE admin.themes
  SET primary_color = primary_color
  WHERE theme_code = v_system_theme_code
    AND is_system = true;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'FAIL: system theme was not updated';
  END IF;

  RAISE NOTICE 'PASS: an ordinary edit of a system theme is not blocked by the guard';
END $$;

ROLLBACK;
