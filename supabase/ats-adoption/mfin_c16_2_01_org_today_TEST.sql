-- C16-2 — rolled-back test: the cut-over checks and the report defaults use the organization's today.
-- Run AFTER mfin_c16_2_01_org_today_PROPOSED.sql, in the Supabase SQL Editor, as postgres. Everything is rolled back.
--   ERROR: C16-2 TEST PASSED (rolled back, nothing saved): ...
--   ERROR: C16-2 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C16-2 TEST FAILED: <what>
--
-- Inside the transaction the organization's time_zone is set to one whose date is NOT UTC's date right now:
-- Pacific/Kiritimati (UTC+14) from 10:00 UTC, Pacific/Honolulu (UTC−10) before it. Then:
--   1. fn_mfin_org_today = the date in that zone (≠ UTC's); an unknown zone name falls back to UTC;
--   2. the cut-over check (fn_mfin_import_center_job_params — the same line migration start / update now carry) accepts the
--      organization's today and refuses the day after it — with Honolulu that day IS UTC's today, which the old check
--      accepted; with Kiritimati the accepted day IS UTC's tomorrow, which the old check refused;
--   3. if a user who may export the trial balance exists, a report run with no date is as of the organization's today.

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c162t.target', 'ZAPPOS', true);

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c162t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_zone text := case when extract(hour from now() at time zone 'UTC') >= 10 then 'Pacific/Kiritimati' else 'Pacific/Honolulu' end;
  v_today date; v_utc date := (now() at time zone 'UTC')::date; v_msg text; c record; v_report text;
begin
  if v_org is null then raise exception 'C16-2 TEST FAILED: c162t.target must be ZAPPOS or AMAZON.'; end if;
  if to_regprocedure('mfin.fn_mfin_org_today(bigint)') is null then raise exception 'C16-2 TEST FAILED: C16-2 is not applied.'; end if;

  -- 1. The helper.
  update admin.organization set time_zone = 'Not/AZone' where organization_id = v_org;
  if mfin.fn_mfin_org_today(v_org) <> v_utc then raise exception 'C16-2 TEST FAILED: an unknown time zone did not fall back to UTC.'; end if;
  update admin.organization set time_zone = v_zone where organization_id = v_org;
  v_today := mfin.fn_mfin_org_today(v_org);
  if v_today <> (now() at time zone v_zone)::date then raise exception 'C16-2 TEST FAILED: org today is %, % says %.', v_today, v_zone, (now() at time zone v_zone)::date; end if;
  if v_today = v_utc then raise exception 'C16-2 TEST STOPPED (rolled back, nothing saved): % and UTC share a date right now; run it again.', v_zone; end if;

  -- 2. The cut-over check. Errors AFTER the date check (e.g. "no session" from the book lookup) are fine: only the
  --    "in the future" refusal is the date check.
  begin
    perform mfin.fn_mfin_import_center_job_params('opening-tb', jsonb_build_object('asOfDate', v_today::text), v_org);
  exception when others then
    get stacked diagnostics v_msg = message_text;
    if position('cannot be in the future' in v_msg) > 0 then
      raise exception 'C16-2 TEST FAILED: the organization''s today (%, %) was refused as "in the future".', v_today, v_zone;
    end if;
  end;
  begin
    perform mfin.fn_mfin_import_center_job_params('opening-tb', jsonb_build_object('asOfDate', (v_today + 1)::text), v_org);
    raise exception 'C16-2 TEST FAILED: the day after the organization''s today (%) was not refused.', v_today + 1;
  exception when others then
    get stacked diagnostics v_msg = message_text;
    if v_msg like 'C16-2 TEST FAILED%' then raise; end if;
    if position('cannot be in the future' in v_msg) = 0 then
      raise exception 'C16-2 TEST FAILED: the day after the organization''s today was refused for another reason: %', v_msg;
    end if;
  end;

  -- 3. The report default, if someone may export the trial balance: the first usable MFIN_ADMIN / FINAD user with DOWNLOAD
  --    on MFIN_RPT_TB in this organization (C10b grants it to both roles).
  v_report := 'not exercised (no MFIN_ADMIN / FINAD user in this organization)';
  for c in
    select ur.auth_user_id as uid, string_agg(distinct ro.role_code::text, ',') as roles
    from admin.user_role ur join admin.role ro on ro.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null
    group by ur.auth_user_id having bool_or(ro.role_code::text in ('MFIN_ADMIN', 'FINAD')) order by 1
  loop
    perform set_config('request.jwt.claims', json_build_object('sub', c.uid, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', c.uid::text, true);
    if admin.fn_session_must_change_password() is not true and admin.fn_session_account_usable()
       and admin.fn_caller_organization_id() is not distinct from v_org
       and admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_RPT_TB'], 'DOWNLOAD') then
      perform set_config('c162t.user', c.uid::text, true);
      perform set_config('c162t.roles', c.roles, true);
      v_report := null;
      exit;
    end if;
    v_report := 'not exercised (no MFIN_ADMIN / FINAD user here is usable with DOWNLOAD on MFIN_RPT_TB)';
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c162t.org', v_org::text, true);
  perform set_config('c162t.zone', v_zone, true);
  perform set_config('c162t.today', v_today::text, true);
  perform set_config('c162t.report', coalesce(v_report, ''), true);
end $$;

-- The report, as that user (only when one was found).
set local role authenticated;
do $$
declare r jsonb;
begin
  if current_setting('c162t.report') <> '' then return; end if;
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c162t.user'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c162t.user'), true);
  r := mfin.fn_mfin_report_export('trial-balance', '{}'::jsonb);
  perform set_config('c162t.asof', coalesce(r->'exportHeader'->>'asOf', ''), true);
end $$;
reset role;

do $$
declare v_today text := current_setting('c162t.today'); v_report text := current_setting('c162t.report');
begin
  if v_report = '' then
    if current_setting('c162t.asof') <> v_today then
      raise exception 'C16-2 TEST FAILED: a trial balance run with no date is as of %, not the organization''s today %.', current_setting('c162t.asof'), v_today;
    end if;
    v_report := format('a trial balance run with no date by %s (%s) is as of %s', current_setting('c162t.user'), current_setting('c162t.roles'), v_today);
  end if;
  raise exception 'C16-2 TEST PASSED (rolled back, nothing saved): org % in % — today % (UTC %); an unknown zone falls back to UTC; the cut-over check accepts % and refuses %; report: %.',
    current_setting('c162t.org'), current_setting('c162t.zone'), v_today, (now() at time zone 'UTC')::date, v_today, (v_today::date + 1), v_report;
end $$;

rollback;
