-- C16-4 — rolled-back test: duplicate grants, duplicate line numbers and contradictory account flags are refused.
-- Run AFTER mfin_c16_4_01_missing_integrity_rules_PROPOSED.sql, in the Supabase SQL Editor, as postgres. Everything is rolled
-- back: the last statement always raises. Read the result from the error text:
--   ERROR: C16-4 TEST PASSED (rolled back, nothing saved): ...
--   ERROR: C16-4 TEST STOPPED (rolled back, nothing saved): <why>
--   ERROR: C16-4 TEST FAILED: <what>
--
-- What it does, inside one transaction that is always rolled back:
--   1. Grant: copies an existing grant of an MFIN interface (same role, interface, privilege)        → refused, 23505.
--      ⚠️ Production's trg_validate_role_interface_privilege runs first and refuses a grant whose role may not hold that
--      interface any more ("Interface % cannot be granted to role %") — e.g. the ADMIN role's grandfathered MFIN grants
--      (C16_DRIFT #21). So the copy is tried on grants of the role's OWN application first (the validator's rule),
--      non-ADMIN roles first, and the next one is tried while the validator refuses; the first copy that gets past
--      the validator must be refused by the unique.
--   2. AR line / 3. AP line: copies an existing line of one of the organization's documents with a new id and
--      the SAME line number → refused, 23505; with the next free line number → accepted;
--   4. Account: copies one of the organization's posting accounts with a new random code and
--      allow_posting = false, allow_manual_posting = true → refused, 23514 (account_posting_semantics_chk);
--      the same copy with allow_manual_posting = false → accepted.
--   Each refusal must name the rule; a refusal by another rule (a line guard, the account hierarchy guard) stops the test
--   with that rule's words. Every new number and code is random per run.

begin;

-- ▼ CHOOSE THE ORGANIZATION: 'ZAPPOS' or 'AMAZON' ▼
select set_config('c164t.target', 'ZAPPOS', true);

do $$
declare
  v_org bigint := case upper(btrim(current_setting('c164t.target'))) when 'ZAPPOS' then 221 when 'AMAZON' then 180 end;
  g record; v_tried int := 0; v_validator_refused int := 0; v_hit boolean := false; l jsonb; a jsonb; v_kind text; v_table regclass; v_parent_col text; v_next int;
  v_msg text; v_state text; v_done text := ''; v_skipped text := ''; v_tag text := upper(left(md5(random()::text || clock_timestamp()::text), 8));
begin
  if v_org is null then raise exception 'C16-4 TEST FAILED: c164t.target must be ZAPPOS or AMAZON.'; end if;
  if to_regclass('mfin.ar_invoice_line_number_uq') is null or to_regclass('mfin.ap_invoice_line_number_uq') is null
     or not exists (select 1 from pg_constraint where conname = 'role_interface_privilege_role_interface_privilege_key')
     or not exists (select 1 from pg_constraint where conname = 'account_posting_semantics_chk' and conrelid = 'mfin.account'::regclass) then
    raise exception 'C16-4 TEST FAILED: C16-4 is not applied (one of its three rules is missing).';
  end if;

  -- 1. A duplicate grant: the first copy the validator lets through must be refused by the unique.
  for g in
    select rip.role_id, rip.interface_id, rip.privilege_id, rip.effect, rip.status, ro.role_code::text as role_code
    from admin.role_interface_privilege rip
    join admin.application_interface ai on ai.interface_id = rip.interface_id
    join admin.role ro on ro.role_id = rip.role_id
    where ai.interface_code like 'MFIN\_%'
    order by (ai.application_id = ro.application_id) desc,
             (ro.role_code::text = 'ADMIN'), rip.role_id, rip.interface_id, rip.privilege_id
    limit 200
  loop
    v_tried := v_tried + 1;
    begin
      insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
      values (g.role_id, g.interface_id, g.privilege_id, g.effect, g.status);
      raise exception 'C16-4 TEST FAILED: a second copy of grant (role % %, interface %, privilege %) was accepted.', g.role_id, g.role_code, g.interface_id, g.privilege_id;
    exception when others then
      get stacked diagnostics v_msg = message_text, v_state = returned_sqlstate;
      if v_msg like 'C16-4 TEST FAILED%' then raise; end if;
      if position('cannot be granted to role' in v_msg) > 0 then v_validator_refused := v_validator_refused + 1; continue; end if;
      if v_state <> '23505' or position('role_interface_privilege_role_interface_privilege_key' in v_msg) = 0 then
        raise exception 'C16-4 TEST STOPPED (rolled back, nothing saved): the duplicate grant was refused, but not by C16-4: [%] %', v_state, v_msg;
      end if;
    end;
    v_hit := true;
    v_done := v_done || format('grant (role %s %s, interface %s, privilege %s): copy refused by the unique (%s earlier candidate(s) refused by the role validator first); ',
                               g.role_id, g.role_code, g.interface_id, g.privilege_id, v_validator_refused);
    exit;
  end loop;
  if not v_hit then
    v_skipped := v_skipped || format('grant: none of %s MFIN grant(s) tried got past trg_validate_role_interface_privilege; ', v_tried);
  end if;

  -- 2 / 3. Duplicate line numbers.
  foreach v_kind in array array['AR', 'AP'] loop
    v_table := case v_kind when 'AR' then 'mfin.ar_invoice_line'::regclass else 'mfin.ap_invoice_line'::regclass end;
    v_parent_col := case v_kind when 'AR' then 'ar_invoice_id' else 'ap_invoice_id' end;
    execute format('select to_jsonb(l) from %s l join %s h on h.id = l.%I where h.organization_id = $1 order by h.invoice_date desc, l.%I, l.line_number limit 1',
                   v_table, case v_kind when 'AR' then 'mfin.ar_invoice' else 'mfin.ap_invoice' end, v_parent_col, v_parent_col)
      into l using v_org;
    if l is null then v_skipped := v_skipped || format('%s line: org %s has none; ', v_kind, v_org); continue; end if;
    execute format('select max(line_number) + 1 from %s where %I = $1', v_table, v_parent_col) into v_next using (l->>v_parent_col)::uuid;

    begin
      execute format('insert into %s select * from jsonb_populate_record(null::%s, $1)', v_table, v_table)
        using l || jsonb_build_object('id', gen_random_uuid());
      raise exception 'C16-4 TEST FAILED: % accepted a second line number % on document %.', v_kind, l->>'line_number', l->>v_parent_col;
    exception when others then
      get stacked diagnostics v_msg = message_text, v_state = returned_sqlstate;
      if v_msg like 'C16-4 TEST FAILED%' then raise; end if;
      if v_state <> '23505' or position(lower(v_kind) || '_invoice_line_number_uq' in v_msg) = 0 then
        raise exception 'C16-4 TEST STOPPED (rolled back, nothing saved): % duplicate line number was refused, but not by C16-4: [%] %', v_kind, v_state, v_msg;
      end if;
    end;
    begin
      execute format('insert into %s select * from jsonb_populate_record(null::%s, $1)', v_table, v_table)
        using l || jsonb_build_object('id', gen_random_uuid(), 'line_number', v_next);
    exception when others then
      get stacked diagnostics v_msg = message_text, v_state = returned_sqlstate;
      if position('_invoice_line_number_uq' in v_msg) > 0 then
        raise exception 'C16-4 TEST FAILED: % line number % (the next free one) was refused by C16-4: %', v_kind, v_next, v_msg;
      end if;
      raise exception 'C16-4 TEST STOPPED (rolled back, nothing saved): % line number % was refused by another rule: [%] %', v_kind, v_next, v_state, v_msg;
    end;
    v_done := v_done || format('%s line: duplicate number %s refused, number %s accepted; ', v_kind, l->>'line_number', v_next);
  end loop;

  -- 4. Contradictory account flags.
  select to_jsonb(ac) into a from mfin.account ac join mfin.chart_of_accounts c on c.id = ac.chart_of_accounts_id
  where c.organization_id = v_org and ac.allow_posting and not ac.control_account and ac.status = 'ACTIVE'
  order by ac.account_code limit 1;
  if a is null then
    v_skipped := v_skipped || format('account: org %s has no active posting account; ', v_org);
  else
    a := a || jsonb_build_object('id', gen_random_uuid(), 'account_code', 'C16-4-' || v_tag, 'account_name', 'C16-4 test ' || v_tag);
    begin
      insert into mfin.account select * from jsonb_populate_record(null::mfin.account, a || '{"allow_posting": false, "allow_manual_posting": true}'::jsonb);
      raise exception 'C16-4 TEST FAILED: an account that takes no postings but takes manual postings was accepted.';
    exception when others then
      get stacked diagnostics v_msg = message_text, v_state = returned_sqlstate;
      if v_msg like 'C16-4 TEST FAILED%' then raise; end if;
      if v_state <> '23514' or position('account_posting_semantics_chk' in v_msg) = 0 then
        raise exception 'C16-4 TEST STOPPED (rolled back, nothing saved): the contradictory account was refused, but not by C16-4: [%] %', v_state, v_msg;
      end if;
    end;
    begin
      insert into mfin.account select * from jsonb_populate_record(null::mfin.account, a || '{"allow_posting": false, "allow_manual_posting": false}'::jsonb);
    exception when others then
      get stacked diagnostics v_msg = message_text, v_state = returned_sqlstate;
      if position('account_posting_semantics_chk' in v_msg) > 0 then
        raise exception 'C16-4 TEST FAILED: a consistent heading account was refused by C16-4: %', v_msg;
      end if;
      raise exception 'C16-4 TEST STOPPED (rolled back, nothing saved): the heading account was refused by another rule: [%] %', v_state, v_msg;
    end;
    v_done := v_done || format('account (copy of %s): no posting + manual posting refused, heading accepted; ', a->>'account_code');
  end if;

  if v_done = '' then raise exception 'C16-4 TEST STOPPED (rolled back, nothing saved): nothing to exercise in org %: %', v_org, v_skipped; end if;
  raise exception 'C16-4 TEST PASSED (rolled back, nothing saved): org %. %Skipped: %.', v_org, v_done, coalesce(nullif(v_skipped, ''), 'none');
end $$;

rollback;
