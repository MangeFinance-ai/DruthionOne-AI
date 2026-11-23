-- Druthion One / MFin C16-2 — "today" is the organization's today, not UTC's, for the cut-over checks and the report defaults.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c16_2_01_org_today_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c16_2_01_org_today_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c16_2_01_org_today_TEST.sql
-- md5 query (read-only, before applying): supabase/ats-adoption/mfin_c16_md5_QUERY.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
-- ⚠️ Changes five LIVE functions, each rebuilt from its live definition at a pinned md5 (CONFIRM WITH mfin_c16_md5_QUERY.sql
--    FIRST — these are the bodies C14b-7a / C13b / C14b-3 / C14b-4 left, as the repository and the test harness have them):
--      mfin.fn_mfin_run_report(text,jsonb)                       c06d4622b0335be9f7fabf8a2393c756 (CRLF; C14b-7a's)
--      mfin.fn_mfin_report_export(text,jsonb)                    16535e06754b05f1258e4afc143f72ba (LF; C13b's)
--      mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)  ae74fbfdf44fb74e97e11127ea1aa1af (LF; C14b-4's)
--      mfin.fn_mfin_migration_start(jsonb)                       ff8e0c7c7268dc36b2901c61ce469222 (LF; C14b-4's)
--      mfin.fn_mfin_migration_update(jsonb)                      74a6c77634b8e16f1858e3b1911662fd (LF; C14b-4's)
--
-- ============================================================================
-- THE DEFECT (C16_DRIFT D1)
-- ============================================================================
-- current_date follows the session time zone, which is UTC on Supabase. So:
--   · "The cut-over date cannot be in the future" (Import Center opening TB, migration run start / update) refused a
--     user east of UTC their own today in their morning (it is still yesterday in UTC), and let a user west of UTC enter
--     tomorrow in their evening;
--   · a report run without a date (the screen sends none) used UTC's today as its as-of / to date — tomorrow's for an
--     evening user west of UTC, yesterday's for a morning user east of it.
-- admin.organization.time_zone (IANA name, entered at organization setup) exists for exactly this and was read only by
-- the year-end rollover.
--
-- ============================================================================
-- THE FIX
-- ============================================================================
-- mfin.fn_mfin_org_today(organization) — today in the organization's time zone; UTC when the organization has none or
--   the stored name is not a time zone PostgreSQL knows (pg_timezone_names), so a bad value cannot break a report.
--   Internal: called only from the SECURITY DEFINER functions below, executable by none of PUBLIC / anon / authenticated.
-- The five functions: each `current_date` becomes fn_mfin_org_today(<the organization the function already resolved>):
--   run_report, report_export: the as-of / to defaults (2 each; the year-start default follows from them);
--   import_center_job_params, migration_start, migration_update: the cut-over "not in the future" check (1 each).
-- Not changed (out of this file's scope, listed in C16_DRIFT D1): the default void / credit / reversal / journal /
-- opening-balance dates, which still take current_date when the caller sends none (the screens always send one).
--
-- Schema: mfin. Transactional.

begin;

create or replace function pg_temp.c16_2_rewrite(p_fn regprocedure, p_md5 text, p_subs jsonb, p_label text)
returns text
language plpgsql
as $$
declare v_def text; v_src text; s jsonb; v_n int;
begin
  select prosrc into v_src from pg_proc where oid = p_fn;
  if md5(v_src) <> p_md5 then
    raise exception '% (drift): % body md5 is %, expected %. Nothing was changed.', p_label, p_fn, md5(v_src), p_md5;
  end if;
  v_def := pg_get_functiondef(p_fn);
  for s in select * from jsonb_array_elements(p_subs) loop
    v_n := (length(v_def) - length(replace(v_def, s->>'old', ''))) / length(s->>'old');
    if v_n <> (s->>'count')::int then
      raise exception '% (drift): in %, "%" occurs % time(s), expected %. Nothing was changed.', p_label, p_fn, s->>'old', v_n, s->>'count';
    end if;
    v_def := replace(v_def, s->>'old', s->>'new');
  end loop;
  execute v_def;
  select md5(prosrc) into v_src from pg_proc where oid = p_fn;
  return v_src;
end $$;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('mfin.fn_mfin_org_today(bigint)') is not null then
    raise exception 'C16-2 preflight: mfin.fn_mfin_org_today(bigint) already exists (already applied?). Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'organization' and column_name = 'time_zone') then
    raise exception 'C16-2 preflight: admin.organization.time_zone is missing. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — Today, in the organization's time zone.
-- ============================================================================
create or replace function mfin.fn_mfin_org_today(p_organization_id bigint)
returns date
language sql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
  select (now() at time zone coalesce(
    (select o.time_zone from admin.organization o
     where o.organization_id = p_organization_id
       and exists (select 1 from pg_catalog.pg_timezone_names z where z.name = o.time_zone)),
    'UTC'))::date
$function$;
revoke all on function mfin.fn_mfin_org_today(bigint) from public, anon, authenticated;
comment on function mfin.fn_mfin_org_today(bigint) is
  'C16-2: today in admin.organization.time_zone (UTC when unset or not a known time zone). Internal — called from SECURITY DEFINER functions only.';

-- ============================================================================
-- PART 3 — The five functions.
-- ============================================================================
do $$
declare v text;
begin
  v := pg_temp.c16_2_rewrite('mfin.fn_mfin_run_report(text,jsonb)'::regprocedure, 'c06d4622b0335be9f7fabf8a2393c756', jsonb_build_array(
    jsonb_build_object('old', 'current_date', 'new', 'mfin.fn_mfin_org_today(v_org)', 'count', 2)), 'C16-2');
  if v <> '8701a512b87cda0a27ff06916c97ddf5' then raise exception 'C16-2: fn_mfin_run_report came out as %, not the expected body.', v; end if;
  v := pg_temp.c16_2_rewrite('mfin.fn_mfin_report_export(text,jsonb)'::regprocedure, '16535e06754b05f1258e4afc143f72ba', jsonb_build_array(
    jsonb_build_object('old', 'current_date', 'new', 'mfin.fn_mfin_org_today(v_org)', 'count', 2)), 'C16-2');
  if v <> '31aadb83a554b656d28efeeedd12d62e' then raise exception 'C16-2: fn_mfin_report_export came out as %, not the expected body.', v; end if;
  v := pg_temp.c16_2_rewrite('mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)'::regprocedure, 'ae74fbfdf44fb74e97e11127ea1aa1af', jsonb_build_array(
    jsonb_build_object('old', 'if v_date > current_date then', 'new', 'if v_date > mfin.fn_mfin_org_today(p_org) then', 'count', 1)), 'C16-2');
  if v <> '47686c19af3fd2bf95418631254737f2' then raise exception 'C16-2: fn_mfin_import_center_job_params came out as %, not the expected body.', v; end if;
  v := pg_temp.c16_2_rewrite('mfin.fn_mfin_migration_start(jsonb)'::regprocedure, 'ff8e0c7c7268dc36b2901c61ce469222', jsonb_build_array(
    jsonb_build_object('old', 'if v_date > current_date then', 'new', 'if v_date > mfin.fn_mfin_org_today(v_org) then', 'count', 1)), 'C16-2');
  if v <> 'acbb4b7c289316cf48cefadcce63b54c' then raise exception 'C16-2: fn_mfin_migration_start came out as %, not the expected body.', v; end if;
  v := pg_temp.c16_2_rewrite('mfin.fn_mfin_migration_update(jsonb)'::regprocedure, '74a6c77634b8e16f1858e3b1911662fd', jsonb_build_array(
    jsonb_build_object('old', 'if v_date > current_date then', 'new', 'if v_date > mfin.fn_mfin_org_today(v_org) then', 'count', 1)), 'C16-2');
  if v <> 'd45c133db57def08749a8442fbabc2cc' then raise exception 'C16-2: fn_mfin_migration_update came out as %, not the expected body.', v; end if;
end $$;

-- ============================================================================
-- PART 4 — Postcheck.
-- ============================================================================
do $$
begin
  if exists (select 1 from pg_proc p where p.oid in ('mfin.fn_mfin_run_report(text,jsonb)'::regprocedure, 'mfin.fn_mfin_report_export(text,jsonb)'::regprocedure,
               'mfin.fn_mfin_import_center_job_params(text,jsonb,bigint)'::regprocedure, 'mfin.fn_mfin_migration_start(jsonb)'::regprocedure,
               'mfin.fn_mfin_migration_update(jsonb)'::regprocedure) and p.prosrc ~ '\ycurrent_date\y') then
    raise exception 'C16-2 postcheck: a rebuilt function still reads current_date.';
  end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_org_today(bigint)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_org_today(bigint)', 'execute') then
    raise exception 'C16-2 postcheck: fn_mfin_org_today must not be executable by anon or authenticated.';
  end if;
  raise notice 'C16-2 applied: cut-over checks and report defaults use each organization''s today (UTC where it has no valid time zone).';
end $$;

drop function pg_temp.c16_2_rewrite(regprocedure, text, jsonb, text);
notify pgrst, 'reload schema';

commit;
