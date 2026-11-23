-- READ-ONLY assertions for 93_ats_candidate_identity_freeze_PROPOSED.sql. Raises on the first failure.
-- A mistyped signature fails loudly: to_regprocedure(...) is null -> raise, never skipped.
do $$
declare
  v_sig constant text := 'ats.tg_candidate_identity_freeze()';
  v_oid oid := to_regprocedure(v_sig);
  p pg_catalog.pg_proc%rowtype;
  t pg_catalog.pg_trigger%rowtype;
  v_def text;
  c text;
begin
  if v_oid is null then raise exception 'FAIL: % missing', v_sig; end if;
  select * into p from pg_catalog.pg_proc where oid = v_oid;
  if pg_get_function_result(v_oid) <> 'trigger' then raise exception 'FAIL: % is not a trigger function', v_sig; end if;
  if not p.prosecdef then raise exception 'FAIL: % is not security definer', v_sig; end if;
  if p.proconfig is distinct from array['search_path=ats, pg_temp'] then raise exception 'FAIL: % proconfig %', v_sig, p.proconfig; end if;
  if p.proowner::regrole::text <> 'postgres' then raise exception 'FAIL: % owner %', v_sig, p.proowner::regrole; end if;
  if has_function_privilege('authenticated', v_sig, 'EXECUTE') or has_function_privilege('anon', v_sig, 'EXECUTE')
     or exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0 and a.privilege_type = 'EXECUTE') then
    raise exception 'FAIL: % is executable by a client role or PUBLIC', v_sig;
  end if;

  -- The trigger: on ats.candidate, enabled, row-level BEFORE UPDATE only (tgtype 19 = ROW 1 + BEFORE 2 + UPDATE 16),
  -- no column list, no WHEN clause, calling this function.
  select * into t from pg_catalog.pg_trigger
   where tgrelid = 'ats.candidate'::regclass and tgname = 'candidate_identity_freeze' and not tgisinternal;
  if not found then raise exception 'FAIL: trigger candidate_identity_freeze on ats.candidate missing'; end if;
  if t.tgfoid <> v_oid then raise exception 'FAIL: candidate_identity_freeze calls another function'; end if;
  if t.tgenabled <> 'O' then raise exception 'FAIL: candidate_identity_freeze is not enabled (tgenabled %)', t.tgenabled; end if;
  if t.tgtype <> 19 then raise exception 'FAIL: candidate_identity_freeze is not ROW BEFORE UPDATE (tgtype %)', t.tgtype; end if;
  if t.tgattr::text <> '' or t.tgqual is not null then raise exception 'FAIL: candidate_identity_freeze has a column list or WHEN clause'; end if;
  -- It fires before the core touch trigger (BEFORE triggers fire in name order), and the touch trigger is still there.
  if not exists (select 1 from pg_trigger where tgrelid = 'ats.candidate'::regclass and tgname = 'candidate_touch' and not tgisinternal) then
    raise exception 'FAIL: core trigger candidate_touch is missing';
  end if;
  if (select min(tgname::text collate "C") from pg_trigger where tgrelid = 'ats.candidate'::regclass and not tgisinternal and (tgtype & 18) = 18)
     <> 'candidate_identity_freeze' then
    raise exception 'FAIL: candidate_identity_freeze is not the first BEFORE UPDATE trigger on ats.candidate';
  end if;

  -- Body: all four fields compared, the READY-or-sent rule, organization-filtered, 55000, and no write.
  v_def := lower(regexp_replace(pg_get_functiondef(v_oid), '\s+', ' ', 'g'));
  foreach c in array array['full_name','email_normalized','phone','linkedin_url'] loop
    if v_def !~ ('new\.' || c || ' is distinct from old\.' || c) then raise exception 'FAIL: % does not compare %', v_sig, c; end if;
  end loop;
  if v_def !~ '\(s\.sent_at is not null or s\.status = ''ready''\)' then
    raise exception 'FAIL: % does not use the rule (sent_at is not null or status = READY)', v_sig;
  end if;
  if v_def !~ 'a\.organization_id = old\.organization_id and a\.candidate_id = old\.id'
     or v_def !~ 's\.organization_id = a\.organization_id and s\.application_id = a\.id' then
    raise exception 'FAIL: % is not filtered by the candidate''s organization and id', v_sig;
  end if;
  if v_def !~ 'errcode = ''55000''' then raise exception 'FAIL: % does not raise 55000', v_sig; end if;
  if v_def ~ '\m(insert into|update ats\.|delete from)\M' then raise exception 'FAIL: % writes', v_sig; end if;
  if v_def !~ 'return new; end' then raise exception 'FAIL: % does not return NEW', v_sig; end if;
end $$;
select 'ats_candidate_identity_freeze verify OK';
