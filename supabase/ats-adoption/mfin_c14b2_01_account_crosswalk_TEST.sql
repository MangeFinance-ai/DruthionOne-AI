-- C14b-2 — rolled-back test of the account crosswalk.
-- Paste the whole file into the Supabase SQL Editor and run it once. NOTHING IS SAVED.
--
-- Choose the organization on the line marked ▼ right after BEGIN: 'ZAPPOS' (221) or 'AMAZON' (180).
--
-- STEP 1, as postgres: C14b-2 must be applied. The organization's primary book and, from its chart, two accounts
-- that accept postings (and a heading or inactive account, if there is one). A SAVER with IMPORT on MFIN_ADM_IMPORT
-- (an OWNER or ACCOUNTANT first, else an MFIN_ADMIN; the PASSED message says which was skipped and why), and a
-- READER with READ but not IMPORT, if any. Each must be an active app user with this organization active and no
-- password change pending. No saver, no book or fewer than two postable accounts = STOPPED.
-- STEP 2, as the saver: refusals first, each naming its problem and writing nothing (the same old code twice, an
-- unknown account, a MAPPED entry with no account, an IGNORED entry naming an account, a heading); then a save of
-- three entries (MAPPED, IGNORED, UNMAPPED); the same save again changes nothing; a remap with expectedVersion; a
-- stale expectedVersion refused; list and status filter; the review queue holds the UNMAPPED entry until it is
-- mapped. The reader can list but not save; a session with no app user is refused.
-- STEP 3, as postgres: exactly three entries exist for the test codes, and CROSSWALK_SAVED was written 3 times.
--   ERROR: C14b-2 TEST PASSED (rolled back, nothing saved). REPORT: {...}
--   ERROR: C14b-2 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C14b-2 TEST FAILED: <what>

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c14b2t.target', 'ZAPPOS', true);

create function pg_temp.c14b2t_session(p_uid uuid, p_org bigint)
returns text
language plpgsql
as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  if admin.fn_session_must_change_password() is true then return 'password change pending'; end if;
  -- ⚠️ admin.fn_session_account_usable(), the check every MFIN RPC makes since 20261007210000 (Auth account usable). NOT
  --    mfin.fn_mfin_is_active_app_user(): 20261007220000 dropped it with admin.app_user, so the repo holds no current body.
  if not admin.fn_session_account_usable() then return 'auth account not usable'; end if;
  if admin.fn_caller_organization_id() is distinct from p_org then
    return format('active organization is %s, not %s', coalesce(admin.fn_caller_organization_id()::text, 'none'), p_org);
  end if;
  return null;
end $$;

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c14b2t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  v_book uuid; v_le uuid; v_a1 text; v_a2 text; v_head text;
  c record; v_reason text; v_saver uuid; v_roles text; v_admin uuid; v_admin_roles text; v_reader uuid; v_why text := ''; v_admin_why text := '';
begin
  if v_org is null then raise exception 'C14b-2 TEST FAILED: c14b2t.target must be ZAPPOS or AMAZON.'; end if;
  if to_regprocedure('mfin.fn_mfin_crosswalk_save(jsonb)') is null then raise exception 'C14b-2 TEST FAILED: C14b-2 is not applied.'; end if;
  -- ⚠️ NOT fn_mfin_resolve_book: since 20261013200000 it refuses (42501) any organization that is not the CALLER's
  --    active one, and this step runs as postgres with no session. The same rule as its no-code branch, read directly:
  --    the organization's oldest ACTIVE book.
  select ab.id into v_book from mfin.accounting_book ab
  where ab.organization_id = v_org and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  if v_book is null then raise exception 'C14b-2 TEST STOPPED (rolled back, nothing saved): org % has no accounting book.', v_org; end if;
  select legal_entity_id into v_le from mfin.accounting_book where id = v_book;
  select min(a.account_code), max(a.account_code) into v_a1, v_a2
  from (select a.account_code from mfin.account a join mfin.chart_of_accounts ch on ch.id = a.chart_of_accounts_id
        where ch.legal_entity_id = v_le and a.status = 'ACTIVE' and a.allow_posting and not a.control_account order by a.account_code limit 2) a;
  if v_a1 is null or v_a1 = v_a2 then raise exception 'C14b-2 TEST STOPPED (rolled back, nothing saved): the book''s chart has fewer than two postable accounts.'; end if;
  select a.account_code into v_head from mfin.account a join mfin.chart_of_accounts ch on ch.id = a.chart_of_accounts_id
  where ch.legal_entity_id = v_le and (a.status <> 'ACTIVE' or not coalesce(a.allow_posting, false)) order by a.account_code limit 1;

  for c in
    select ur.auth_user_id as uid, string_agg(distinct r.role_code::text, ',' order by r.role_code::text) as roles,
           bool_or(r.role_code::text in ('OWNER', 'ACCOUNTANT')) as preferred, bool_or(r.role_code::text = 'MFIN_ADMIN') as admin
    from admin.user_role ur join admin.role r on r.role_id = ur.role_id
    where ur.organization_id = v_org and ur.status and ur.auth_user_id is not null group by 1 order by 1
  loop
    v_reason := pg_temp.c14b2t_session(c.uid, v_org);
    if v_reason is null and not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ADM_IMPORT'], 'IMPORT') then
      v_reason := 'lacks IMPORT on MFIN_ADM_IMPORT';
      if v_reader is null and admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_ADM_IMPORT'], 'READ') then v_reader := c.uid; end if;
    end if;
    if c.preferred then
      if v_reason is null and v_saver is null then v_saver := c.uid; v_roles := c.roles; elsif v_reason is not null then v_why := v_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    elsif c.admin then
      if v_reason is null and v_admin is null then v_admin := c.uid; v_admin_roles := c.roles; elsif v_reason is not null then v_admin_why := v_admin_why || format('%s (%s): %s; ', c.uid, c.roles, v_reason); end if;
    end if;
  end loop;
  perform set_config('request.jwt.claims', '', true); perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('c14b2t.preferred', (v_saver is not null)::text, true);
  perform set_config('c14b2t.why', coalesce(nullif(v_why, ''), 'nobody holds the OWNER or ACCOUNTANT role in this organization'), true);
  if v_saver is null then v_saver := v_admin; v_roles := v_admin_roles; end if;
  if v_saver is null then
    raise exception 'C14b-2 TEST STOPPED (rolled back, nothing saved): nobody in org % can save a crosswalk. OWNER/ACCOUNTANT: %. MFIN_ADMIN: %', v_org, current_setting('c14b2t.why'), coalesce(nullif(v_admin_why, ''), 'none');
  end if;
  perform set_config('c14b2t.org', v_org::text, true);
  perform set_config('c14b2t.book', v_book::text, true);
  perform set_config('c14b2t.saver', v_saver::text, true);
  perform set_config('c14b2t.roles', v_roles, true);
  perform set_config('c14b2t.reader', coalesce(v_reader::text, ''), true);
  perform set_config('c14b2t.a1', v_a1, true);
  perform set_config('c14b2t.a2', v_a2, true);
  perform set_config('c14b2t.head', coalesce(v_head, ''), true);
  perform set_config('c14b2t.tag', 'C14B2-' || upper(left(md5(random()::text), 6)), true);
end $$;

set local role authenticated;
do $$
declare
  t text := current_setting('c14b2t.tag'); v_a1 text := current_setting('c14b2t.a1'); v_a2 text := current_setting('c14b2t.a2');
  v_head text := nullif(current_setting('c14b2t.head'), ''); v_reader text := nullif(current_setting('c14b2t.reader'), '');
  r jsonb; v_refused jsonb := '{}'::jsonb; x record; v_msg text; v_ver int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', current_setting('c14b2t.saver'), 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', current_setting('c14b2t.saver'), true);

  -- Refusals: each names its problem; nothing is written.
  for x in select * from (values
      ('sameCodeTwice', jsonb_build_array(jsonb_build_object('sourceCode', t || '-A', 'accountCode', v_a1), jsonb_build_object('sourceCode', lower(t) || '-a', 'status', 'IGNORED')), 'appears twice'),
      ('unknownAccount', jsonb_build_array(jsonb_build_object('sourceCode', t || '-A', 'accountCode', 'NO-SUCH-ACCOUNT-C14B2')), 'is not in this book''s chart'),
      ('mappedWithoutAccount', jsonb_build_array(jsonb_build_object('sourceCode', t || '-A', 'status', 'MAPPED')), 'needs an accountCode'),
      ('ignoredWithAccount', jsonb_build_array(jsonb_build_object('sourceCode', t || '-A', 'status', 'IGNORED', 'accountCode', v_a1)), 'cannot name an account'),
      ('heading', case when v_head is null then null else jsonb_build_array(jsonb_build_object('sourceCode', t || '-A', 'accountCode', v_head)) end, 'does not accept postings')
    ) as z(label, entries, expect) loop
    continue when x.entries is null;
    begin
      perform mfin.fn_mfin_crosswalk_save(jsonb_build_object('entries', x.entries));
      raise exception 'C14b-2 TEST FAILED: % was saved.', x.label;
    exception when others then
      if sqlerrm like 'C14b-2 TEST FAILED%' or position(x.expect in sqlerrm) = 0 then raise exception 'C14b-2 TEST FAILED: % refused for the wrong reason: %', x.label, sqlerrm; end if;
      v_refused := v_refused || jsonb_build_object(x.label, sqlerrm);
    end;
  end loop;
  if (mfin.fn_mfin_crosswalk_list(jsonb_build_object()) -> 'rows') @> jsonb_build_array(jsonb_build_object('sourceCode', t || '-A')) then
    raise exception 'C14b-2 TEST FAILED: a refused save wrote an entry.';
  end if;

  -- Save three; the same save again changes nothing.
  r := mfin.fn_mfin_crosswalk_save(jsonb_build_object('entries', jsonb_build_array(
         jsonb_build_object('sourceCode', t || '-A', 'sourceName', 'Old bank', 'accountCode', v_a1),
         jsonb_build_object('sourceCode', t || '-B', 'sourceName', 'Old suspense', 'status', 'IGNORED'),
         jsonb_build_object('sourceCode', t || '-C', 'sourceName', 'Old misc'))));
  if (r->>'created')::int <> 3 or r->'rows'->0->>'status' <> 'MAPPED' or r->'rows'->0->>'accountCode' <> v_a1 or r->'rows'->2->>'status' <> 'UNMAPPED' then
    raise exception 'C14b-2 TEST FAILED: the save returned %.', r;
  end if;
  r := mfin.fn_mfin_crosswalk_save(jsonb_build_object('entries', jsonb_build_array(
         jsonb_build_object('sourceCode', t || '-A', 'sourceName', 'Old bank', 'accountCode', v_a1),
         jsonb_build_object('sourceCode', t || '-B', 'sourceName', 'Old suspense', 'status', 'IGNORED'),
         jsonb_build_object('sourceCode', t || '-C', 'sourceName', 'Old misc'))));
  if (r->>'unchanged')::int <> 3 or (r->>'created')::int + (r->>'updated')::int <> 0 then raise exception 'C14b-2 TEST FAILED: the same save again returned %.', r; end if;

  -- Remap with expectedVersion; a stale version is refused.
  r := mfin.fn_mfin_crosswalk_save(jsonb_build_object('entries', jsonb_build_array(jsonb_build_object('sourceCode', t || '-A', 'accountCode', v_a2, 'expectedVersion', 1))));
  if (r->>'updated')::int <> 1 or r->'rows'->0->>'accountCode' <> v_a2 or (r->'rows'->0->>'version')::int <> 2 then raise exception 'C14b-2 TEST FAILED: the remap returned %.', r; end if;
  begin
    perform mfin.fn_mfin_crosswalk_save(jsonb_build_object('entries', jsonb_build_array(jsonb_build_object('sourceCode', t || '-A', 'accountCode', v_a1, 'expectedVersion', 1))));
    raise exception 'C14b-2 TEST FAILED: a stale version was saved.';
  exception when others then
    if sqlerrm like 'C14b-2 TEST FAILED%' or position('changed by someone else' in sqlerrm) = 0 then raise exception 'C14b-2 TEST FAILED: stale version refused for the wrong reason: %', sqlerrm; end if;
    v_refused := v_refused || jsonb_build_object('staleVersion', sqlerrm);
  end;

  -- List, filter, review queue.
  r := mfin.fn_mfin_crosswalk_list('{"status": "UNMAPPED"}'::jsonb);
  if not exists (select 1 from jsonb_array_elements(r->'rows') e where e->>'sourceCode' = t || '-C') then raise exception 'C14b-2 TEST FAILED: UNMAPPED filter returned %.', r; end if;
  r := mfin.fn_mfin_crosswalk_review_queue('{}'::jsonb);
  if not exists (select 1 from jsonb_array_elements(r->'rows') e where e->>'sourceCode' = t || '-C' and e->>'reason' = 'UNMAPPED')
     or exists (select 1 from jsonb_array_elements(r->'rows') e where e->>'sourceCode' in (t || '-A', t || '-B')) then
    raise exception 'C14b-2 TEST FAILED: the review queue is %.', r;
  end if;
  r := mfin.fn_mfin_crosswalk_save(jsonb_build_object('entries', jsonb_build_array(jsonb_build_object('sourceCode', t || '-C', 'accountCode', v_a1))));
  r := mfin.fn_mfin_crosswalk_review_queue('{}'::jsonb);
  if exists (select 1 from jsonb_array_elements(r->'rows') e where e->>'sourceCode' like t || '%') then raise exception 'C14b-2 TEST FAILED: a mapped entry is still in the review queue.'; end if;

  -- Reader and no-app-user.
  if v_reader is not null then
    perform set_config('request.jwt.claims', json_build_object('sub', v_reader, 'role', 'authenticated')::text, true);
    perform set_config('request.jwt.claim.sub', v_reader, true);
    perform mfin.fn_mfin_crosswalk_list('{}'::jsonb);
    begin
      perform mfin.fn_mfin_crosswalk_save(jsonb_build_object('entries', jsonb_build_array(jsonb_build_object('sourceCode', t || '-R'))));
      raise exception 'C14b-2 TEST FAILED: a user without IMPORT saved a crosswalk entry.';
    exception when others then
      if sqlerrm like 'C14b-2 TEST FAILED%' or sqlerrm not like 'You do not have permission%' then raise exception 'C14b-2 TEST FAILED: the reader was refused for the wrong reason: %', sqlerrm; end if;
      v_refused := v_refused || jsonb_build_object('readerSave', sqlerrm);
    end;
  end if;
  v_msg := gen_random_uuid()::text;
  perform set_config('request.jwt.claims', json_build_object('sub', v_msg, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', v_msg, true);
  begin
    perform mfin.fn_mfin_crosswalk_list('{}'::jsonb);
    raise exception 'C14b-2 TEST FAILED: a session with no app user read the crosswalk.';
  exception when others then
    if sqlerrm like 'C14b-2 TEST FAILED%' then raise; end if;
    v_refused := v_refused || jsonb_build_object('sessionWithoutAppUser', sqlerrm);
  end;
  perform set_config('c14b2t.result', jsonb_build_object('refused', v_refused)::text, true);
end $$;

reset role;
do $$
declare v_res jsonb := current_setting('c14b2t.result')::jsonb; v_n int; v_audit int;
begin
  select count(*) into v_n from mfin.account_crosswalk where organization_id = current_setting('c14b2t.org')::bigint and source_code like current_setting('c14b2t.tag') || '%';
  if v_n <> 3 then raise exception 'C14b-2 TEST FAILED: % entries exist for the test codes; expected 3.', v_n; end if;
  select count(*) into v_audit from mfin.audit_event where event_type = 'CROSSWALK_SAVED' and actor = current_setting('c14b2t.saver')::uuid and occurred_at >= now();
  if v_audit <> 3 then raise exception 'C14b-2 TEST FAILED: % CROSSWALK_SAVED rows; expected 3 (save, remap, map C).', v_audit; end if;
  raise exception 'C14b-2 TEST PASSED (rolled back, nothing saved): as % (%): % refusals named their problem and wrote nothing; save / identical re-save / remap / stale version / filter / review queue; %.% REPORT: %',
    current_setting('c14b2t.saver'), current_setting('c14b2t.roles'),
    (select count(*) from jsonb_object_keys(v_res->'refused')),
    case when v_res->'refused' ? 'readerSave' then 'a READ-only user could list but not save' else 'no READ-only user was found (only the no-app-user refusal ran)' end,
    case when current_setting('c14b2t.preferred')::boolean then '' else ' OWNER/ACCOUNTANT not exercised: ' || current_setting('c14b2t.why') end
    || case when current_setting('c14b2t.head') = '' then ' The heading refusal was not exercised: the chart has no heading or inactive account.' else '' end,
    jsonb_pretty(v_res);
end $$;

rollback;
