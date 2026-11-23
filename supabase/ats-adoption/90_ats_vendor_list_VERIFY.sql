-- READ-ONLY assertions for 90_ats_vendor_list_PROPOSED.sql. Raises on the first failure.
-- A mistyped signature fails loudly: to_regprocedure(...) is null -> raise, never skipped.
do $$
declare
  v_sig constant text := 'ats.fn_list_vendors()';
  v_oid oid := to_regprocedure(v_sig);
  p pg_catalog.pg_proc%rowtype;
  v_def text;
  v_bad text;
begin
  if v_oid is null then raise exception 'FAIL: % missing', v_sig; end if;
  select * into p from pg_catalog.pg_proc where oid = v_oid;
  if not p.prosecdef then raise exception 'FAIL: % is not security definer', v_sig; end if;
  if p.proconfig is distinct from array['search_path=ats, pg_temp'] then raise exception 'FAIL: % proconfig %', v_sig, p.proconfig; end if;
  if p.proowner::regrole::text <> 'postgres' then raise exception 'FAIL: % owner %', v_sig, p.proowner::regrole; end if;
  if p.provolatile <> 's' then raise exception 'FAIL: % is not STABLE (it must stay read-only)', v_sig; end if;
  if pg_get_function_result(v_oid) <> 'jsonb' then raise exception 'FAIL: % does not return jsonb', v_sig; end if;
  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then raise exception 'FAIL: authenticated cannot execute %', v_sig; end if;
  if has_function_privilege('anon', v_sig, 'EXECUTE') then raise exception 'FAIL: anon can execute %', v_sig; end if;
  if exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
              where a.grantee = 0 and a.privilege_type = 'EXECUTE') then
    raise exception 'FAIL: PUBLIC can execute %', v_sig;
  end if;

  -- Body checks on the stored definition, whitespace-collapsed and lower-cased.
  v_def := lower(regexp_replace(pg_get_functiondef(v_oid), '\s+', ' ', 'g'));
  if v_def !~ 'ats\.fn_guard_79 ?\( ?array\[''ats_vendor'', ?''ats_submission'', ?''ats_opening''\], ?''read'' ?\)' then
    raise exception 'FAIL: % is not gated by fn_guard_79(ATS_VENDOR|ATS_SUBMISSION|ATS_OPENING, READ)', v_sig;
  end if;
  if v_def !~ 'organization_id = v_org' then raise exception 'FAIL: % is not filtered by the caller organization', v_sig; end if;
  -- Column leak: no mfin.vendor column other than the four allowed may be named anywhere in the definition (on live
  -- this walks the real column list: tax_identifier, bank_*, status, ...), and no whole-row form may be used.
  select string_agg(a.attname, ', ' order by a.attnum) into v_bad
    from pg_catalog.pg_attribute a
   where a.attrelid = 'mfin.vendor'::regclass and a.attnum > 0 and not a.attisdropped
     and a.attname not in ('id','organization_id','vendor_code','vendor_name')
     and v_def ~ ('\m' || regexp_replace(lower(a.attname), '([^a-z0-9_])', '\\\1', 'g') || '\M');
  if v_bad is not null then raise exception 'FAIL: % names other mfin.vendor column(s): %', v_sig, v_bad; end if;
  if v_def ~ '\*|to_jsonb|to_json\M|row_to_json|\mrow ?\(|jsonb_agg ?\( ?v ?[,)]|\mv\.\*' then
    raise exception 'FAIL: % uses a whole-row or star form', v_sig;
  end if;
  -- Exactly three keys are built, and they are the three allowed ones.
  if (select count(*) from regexp_matches(v_def, '''[a-z_]+'', ?v\.', 'g')) <> 3
     or v_def !~ '''id'', ?v\.id, ?''vendor_code'', ?v\.vendor_code, ?''vendor_name'', ?v\.vendor_name ?\)' then
    raise exception 'FAIL: % does not build exactly id, vendor_code, vendor_name', v_sig;
  end if;
  if (select count(*) from regexp_matches(v_def, '\mv\.[a-z_]+', 'g')) <> 6 then
    raise exception 'FAIL: % reads mfin.vendor columns outside the expected six references', v_sig;
  end if;
  -- Read-only: no write statement, no lock.
  if v_def ~ '\m(insert into|update|delete from|for update|for share|truncate)\M' then
    raise exception 'FAIL: % writes or locks', v_sig;
  end if;

  -- 90 grants nothing on mfin.vendor to a client role beyond what was there: no direct ATS path to the table.
  -- (Scratch stub: no grant at all. Live: whatever MFIN granted; this only reports, it cannot know the baseline.)
  if has_table_privilege('anon', 'mfin.vendor', 'SELECT') then raise exception 'FAIL: anon can select mfin.vendor'; end if;
end $$;
select 'ats_vendor_list verify OK';
