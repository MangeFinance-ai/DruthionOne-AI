-- ⚠️ LIVE SNAPSHOT — NOT A MIGRATION. Do not apply this file; it records what production holds.
--
-- What:   pg_get_functiondef('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure)
-- From:   production (Supabase project ftvphmlllttgtpmmgzvp), captured by the owner on 2026-10-24,
--         copied from the SQL Editor's results cell. The copy came out CSV-quoted (a "def" header line,
--         outer double quotes, every " doubled); that quoting was removed and nothing else was changed.
-- Why:    C14c's preflight found the live body md5 f61d6b75ba004274262b1d598fc033b8, not the repo's.
--
-- ⚠️ LINE ENDINGS. Production's function body (prosrc, the text between the $function$ markers) has CRLF
--    line endings: 409 of them. This file is stored with LF, because the repository's .gitattributes forces LF
--    on every text file (a committed CR would be normalised away). To reproduce production's exact body,
--    take the text between the two $function$ markers and replace every "\n" with "\r\n":
--        body with LF   (as stored here, and as in 20260930236000_mfin_go_live.sql)  md5 9dc351ffa680d83d30566f90eb654b24
--        body with CRLF (production's prosrc)                                          md5 f61d6b75ba004274262b1d598fc033b8
--    The results-cell copy itself had already lost the CRs; the CRLF md5 above was recomputed and matches
--    production's exactly.
--
-- Compared with the repo (2026-10-24): with the CRs removed, the body is identical to the body of
-- mfin.fn_mfin_import_run in supabase/migrations/20260930236000_mfin_go_live.sql (renamed to
-- fn_mfin_import_run_core by 20260930239000, which renames only and cannot change a body). All 410 lines
-- match; the only difference is the line endings. Whitespace only, no behaviour change. Nothing in the repo
-- produced the CRs (the migration's one commit, 2282b81, stores LF); it was evidently applied from a
-- Windows working copy with core.autocrlf (see .gitattributes). Not schema drift in behaviour; but any md5
-- pin of a live function body applied the same way must expect CRLF (noted for C16).
--
-- C14's four substitutions (fn_mfin_import_center_core_patch) each occur exactly once in this body.
-- C14c (mfin_c14c_01_old_import_open_ar_duplicates) pins f61d6b75… as its "before" and d22a3751… as its "after".

CREATE OR REPLACE FUNCTION mfin.fn_mfin_import_run_core(p_entity text, p_file_name text, p_rows jsonb, p_dry_run boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint; v_actor uuid := auth.uid(); v_entity text := lower(btrim(coalesce(p_entity, '')));
  v_screen text; v_job uuid; v_item record; v_row jsonb; v_issues jsonb; v_status text; v_new uuid;
  v_key text; v_seen text[] := '{}'; v_out jsonb := '[]'::jsonb; v_bad text;
  v_created int := 0; v_rejected int := 0; v_failed int := 0; v_valid int := 0;
  f record; v_val text;
  -- resolved per row
  v_le uuid; v_le_ccy text; v_chart uuid; v_term uuid; v_ccy text; v_ctrl uuid; v_customer uuid; v_parent uuid;
  v_type text; v_normal text; v_active boolean; v_start date; v_end date; v_n int; v_row_count int;
  v_sole_le uuid; v_le_count int; v_cust_term uuid;
  v_new_codes jsonb := '{}'::jsonb;   -- account code → id, for parents created earlier in this file
  -- open items (opening balances)
  v_vendor uuid; v_party_term uuid; v_party_ccy text; v_book uuid; v_period uuid; v_gl_date date; v_due date;
  v_proj uuid; v_ob_acct uuid; v_amount text; v_period_code text; v_first_start date; v_inv_date date;
begin
  -- ── Who may ─────────────────────────────────────────────────────────────────
  v_screen := case v_entity when 'customer' then 'MFIN_MI_CUSTOMER' when 'vendor' then 'MFIN_MO_VENDOR'
                            when 'project' then 'MFIN_ADM_PROJECT' when 'account' then 'MFIN_ADM_COA'
                            when 'open-ar' then 'MFIN_MI_INVOICE' when 'open-ap' then 'MFIN_MO_INVOICE' end;
  if v_screen is null then
    raise exception 'Unknown import type "%". Supported: customer, vendor, project, account, open-ar, open-ap.', p_entity
      using errcode = 'invalid_parameter_value';
  end if;
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'CREATE');
  if not mfin.fn_mfin_has_privilege(v_org, array[v_screen], 'CREATE') then
    raise exception 'You can import % records only if you can create them by hand in this organization.', v_entity
      using errcode = '42501';
  end if;

  -- ── What was sent ───────────────────────────────────────────────────────────
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    raise exception 'The rows must be a list.' using errcode = 'invalid_parameter_value';
  end if;
  v_row_count := jsonb_array_length(p_rows);
  if v_row_count = 0 then raise exception 'The file has no rows to import.' using errcode = 'invalid_parameter_value'; end if;
  if v_row_count > 5000 then
    raise exception 'At most 5,000 rows can be imported at once; this file has %. Split it.', v_row_count
      using errcode = 'invalid_parameter_value';
  end if;
  select string_agg(distinct k, ', ') into v_bad
  from jsonb_array_elements(p_rows) r, jsonb_object_keys(case when jsonb_typeof(r) = 'object' then r else '{}'::jsonb end) k
  where k not in (select field_key from mfin.fn_mfin_import_field_spec(v_entity));
  if v_bad is not null then
    raise exception 'The rows contain field(s) this import does not accept: %.', v_bad using errcode = 'invalid_parameter_value';
  end if;
  if exists (select 1 from jsonb_array_elements(p_rows) r where jsonb_typeof(r) <> 'object') then
    raise exception 'Every row must be an object of field → value.' using errcode = 'invalid_parameter_value';
  end if;

  -- One import at a time per organization: codes carry no unique index, so the
  -- duplicate check is only sound while nobody else is writing the same codes.
  perform pg_advisory_xact_lock(hashtextextended('mfin.import:' || v_org, 0));

  select count(*), min(id::text)::uuid into v_le_count, v_sole_le
  from mfin.legal_entity where organization_id = v_org and status = 'ACTIVE';

  if not p_dry_run then
    insert into mfin.import_job (organization_id, entity_code, file_name, status_code, total_rows, created_by)
    values (v_org, v_entity, nullif(btrim(coalesce(p_file_name, '')), ''), 'NOTHING_IMPORTED', v_row_count, v_actor)
    returning id into v_job;
  end if;

  for v_item in select value, ordinality from jsonb_array_elements(p_rows) with ordinality loop
    -- normalise: trim every value; empty → absent
    select coalesce(jsonb_object_agg(key, btrim(value)) filter (where btrim(value) <> ''), '{}'::jsonb) into v_row
    from jsonb_each_text(v_item.value);
    v_issues := '[]'::jsonb;
    v_key := coalesce(v_row->>'code', v_row->>'reference');

    -- ── Field rules ───────────────────────────────────────────────────────────
    for f in select * from mfin.fn_mfin_import_field_spec(v_entity) loop
      v_val := v_row->>f.field_key;
      if v_val is null then
        if f.required then
          v_issues := v_issues || mfin.fn_mfin_import_issue('REQUIRED_VALUE_MISSING', f.field_key, f.field_key || ' is required.');
        end if;
        continue;
      end if;
      if f.max_length is not null and length(v_val) > f.max_length then
        v_issues := v_issues || mfin.fn_mfin_import_issue('VALUE_TOO_LONG', f.field_key,
          format('%s allows %s characters; this row has %s.', f.field_key, f.max_length, length(v_val)));
      end if;
      if f.kind = 'boolean' and mfin.fn_mfin_import_bool(v_val) is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNPARSEABLE_BOOLEAN', f.field_key,
          format('%s could not be read as yes or no: "%s".', f.field_key, v_val));
      end if;
      if f.kind = 'amount' and (v_val !~ '^\d+(\.\d+)?$' or v_val ~ '^0+(\.0+)?$') then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', f.field_key,
          format('%s must be a positive number without currency symbols or thousands separators: "%s".', f.field_key, v_val));
      end if;
      if f.kind = 'date' and v_val !~ '^\d{4}-\d{2}-\d{2}$' then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', f.field_key,
          format('%s must be a date written YYYY-MM-DD: "%s".', f.field_key, v_val));
      end if;
    end loop;

    -- ── Duplicates ────────────────────────────────────────────────────────────
    if v_key is not null then
      if upper(v_key) = any(v_seen) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('DUPLICATE_IN_FILE', case when v_entity like 'open-%' then 'reference' else 'code' end,
          format('"%s" appears more than once in this file; only its first row is imported.', v_key));
      else
        v_seen := v_seen || upper(v_key);
      end if;
    end if;

    -- ── Legal entity (sole one, or named) ─────────────────────────────────────
    v_le := null;
    if v_row ? 'legalEntityCode' then
      select id into v_le from mfin.legal_entity
      where organization_id = v_org and status = 'ACTIVE' and upper(legal_entity_code) = upper(v_row->>'legalEntityCode');
      if v_le is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'legalEntityCode',
          format('Unknown legal entity code: %s.', v_row->>'legalEntityCode'));
      end if;
    elsif v_le_count = 1 then
      v_le := v_sole_le;
    else
      v_issues := v_issues || mfin.fn_mfin_import_issue(case when v_le_count = 0 then 'UNRESOLVED_REFERENCE' else 'REQUIRED_VALUE_MISSING' end,
        'legalEntityCode', case when v_le_count = 0
          then 'This organization has no legal entity yet. Run MFIN setup first.'
          else 'This organization has several legal entities; say which one in a legalEntityCode column.' end);
    end if;
    v_le_ccy := null; v_chart := null;
    if v_le is not null then
      select functional_currency_code into v_le_ccy from mfin.legal_entity where id = v_le;
      select id into v_chart from mfin.chart_of_accounts where legal_entity_id = v_le and status = 'ACTIVE'
      order by created_at limit 1;
    end if;

    -- ── Entity-specific references ────────────────────────────────────────────
    v_term := null; v_ccy := null; v_ctrl := null; v_customer := null; v_cust_term := null; v_parent := null; v_type := null; v_normal := null;
    if v_entity in ('customer','vendor','project') then
      if v_row ? 'paymentTermCode' then
        select id into v_term from mfin.payment_term
        where organization_id = v_org and status = 'ACTIVE' and upper(term_code) = upper(v_row->>'paymentTermCode');
        if v_term is null then
          v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'paymentTermCode',
            format('Unknown payment term code: %s.', v_row->>'paymentTermCode'));
        end if;
      end if;
      v_ccy := upper(coalesce(v_row->>'currencyCode', v_le_ccy));
      if v_row ? 'currencyCode' and not exists (select 1 from mfin.currency where currency_code = upper(v_row->>'currencyCode')) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'currencyCode',
          format('Unknown currency code: %s.', v_row->>'currencyCode'));
      end if;
    end if;

    if v_entity = 'project' and v_row ? 'customerCode' then
      select c.id, c.payment_term_id into v_customer, v_cust_term from mfin.customer c
      where c.organization_id = v_org and upper(c.customer_code) = upper(v_row->>'customerCode')
      order by c.created_at limit 1;
      if v_customer is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'customerCode',
          format('Unknown customer code: %s.', v_row->>'customerCode'));
      elsif not (v_row ? 'paymentTermCode') then
        v_term := v_cust_term;   -- a customer's project bills on the customer's terms
      end if;
    end if;

    if v_entity in ('customer','vendor','project','open-ar','open-ap') and v_term is null and not (v_row ? 'paymentTermCode') then
      -- default: NET30, else the shortest active term
      select id into v_term from mfin.payment_term where organization_id = v_org and status = 'ACTIVE'
      order by (upper(term_code) = 'NET30') desc, due_days, term_code limit 1;
      if v_term is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'paymentTermCode',
          'This organization has no payment terms yet. Run MFIN setup first.');
      end if;
    end if;

    if v_entity in ('customer','vendor') and v_chart is not null then
      select id into v_ctrl from mfin.account
      where chart_of_accounts_id = v_chart and status = 'ACTIVE'
        and account_code = case v_entity when 'customer' then '1100' else '2000' end;
      if v_ctrl is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', null,
          format('The chart has no active %s control account (%s).',
                 case v_entity when 'customer' then 'receivable' else 'payable' end,
                 case v_entity when 'customer' then '1100' else '2000' end));
      end if;
    end if;

    if v_entity = 'account' then
      if v_chart is null and v_le is not null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', null, 'This legal entity has no chart of accounts yet.');
      end if;
      v_type := upper(replace(v_row->>'type', ' ', '_'));
      v_type := case v_type when 'INCOME' then 'REVENUE' when 'COGS' then 'COST_OF_REVENUE' when 'COST' then 'COST_OF_REVENUE'
                            when 'LIABILITIES' then 'LIABILITY' when 'ASSETS' then 'ASSET' when 'EXPENSES' then 'EXPENSE' else v_type end;
      if v_type is not null and v_type not in ('ASSET','LIABILITY','EQUITY','REVENUE','EXPENSE','COST_OF_REVENUE') then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'type',
          format('Account type must be Asset, Liability, Equity, Revenue, Expense or Cost of revenue: "%s".', v_row->>'type'));
      end if;
      v_normal := upper(coalesce(v_row->>'normalBalance',
                  case when v_type in ('ASSET','EXPENSE','COST_OF_REVENUE') then 'DEBIT' else 'CREDIT' end));
      if v_normal not in ('DEBIT','CREDIT') then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'normalBalance',
          format('Normal balance must be Debit or Credit: "%s".', v_row->>'normalBalance'));
      end if;
      if v_row ? 'parentCode' and v_chart is not null then
        v_parent := coalesce((v_new_codes->>(v_chart::text || ':' || upper(v_row->>'parentCode')))::uuid,
                             (select id from mfin.account where chart_of_accounts_id = v_chart and upper(account_code) = upper(v_row->>'parentCode') limit 1));
        if v_parent is null then
          v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'parentCode',
            format('Unknown parent account code: %s (a parent must exist already or appear earlier in the file).', v_row->>'parentCode'));
        end if;
      end if;
    end if;

    -- ── Open items (opening balances): the party, its terms, the GL date ──────
    v_vendor := null; v_party_term := null; v_party_ccy := null; v_book := null; v_period := null;
    v_gl_date := null; v_due := null; v_proj := null; v_ob_acct := null; v_inv_date := null;
    if v_entity in ('open-ar','open-ap') then
      if v_entity = 'open-ar' and v_row ? 'customerCode' then
        select c.id, c.payment_term_id, c.default_currency_code into v_customer, v_party_term, v_party_ccy
        from mfin.customer c where c.organization_id = v_org and upper(c.customer_code) = upper(v_row->>'customerCode')
        order by c.created_at limit 1;
        if v_customer is null then
          v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'customerCode',
            format('Unknown customer code: %s. Import customers first.', v_row->>'customerCode'));
        end if;
      elsif v_entity = 'open-ap' and v_row ? 'vendorCode' then
        select v.id, v.payment_term_id, v.default_currency_code into v_vendor, v_party_term, v_party_ccy
        from mfin.vendor v where v.organization_id = v_org and upper(v.vendor_code) = upper(v_row->>'vendorCode')
        order by v.created_at limit 1;
        if v_vendor is null then
          v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'vendorCode',
            format('Unknown vendor code: %s. Import vendors first.', v_row->>'vendorCode'));
        end if;
      end if;
      if v_row ? 'currencyCode' and not exists (select 1 from mfin.currency where currency_code = upper(v_row->>'currencyCode')) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'currencyCode',
          format('Unknown currency code: %s.', v_row->>'currencyCode'));
      end if;
      if v_le is not null and (v_row->>'invoiceDate') ~ '^\d{4}-\d{2}-\d{2}$' then
        v_inv_date := (v_row->>'invoiceDate')::date;
        select ab.id into v_book from mfin.accounting_book ab where ab.legal_entity_id = v_le and ab.status = 'ACTIVE'
        order by ab.created_at limit 1;
        -- The GL date is the invoice date when a period covers it. An invoice from
        -- before MFIN's first period is dated the first day of that period: the
        -- balance is what is carried forward, and the due date keeps its age.
        select ap.id, ap.status_code, ap.start_date into v_period, v_period_code, v_first_start
        from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
        join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE'
        where ab.id = v_book and v_inv_date between ap.start_date and ap.end_date limit 1;
        if v_period is not null then
          v_gl_date := v_inv_date;
        else
          select ap.id, ap.status_code, ap.start_date into v_period, v_period_code, v_first_start
          from mfin.accounting_book ab join mfin.fiscal_year fy on fy.fiscal_calendar_id = ab.fiscal_calendar_id
          join mfin.accounting_period ap on ap.fiscal_year_id = fy.id and ap.status = 'ACTIVE'
          where ab.id = v_book and ap.start_date > v_inv_date order by ap.start_date limit 1;
          v_gl_date := v_first_start;
        end if;
        if v_period is null then
          v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', 'invoiceDate',
            format('No accounting period covers %s or anything after it.', v_inv_date));
        elsif v_period_code <> 'OPEN' then
          v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'invoiceDate',
            format('The accounting period for %s is closed.', v_gl_date));
        end if;
        if v_row ? 'dueDate' and (v_row->>'dueDate') ~ '^\d{4}-\d{2}-\d{2}$' then
          v_due := (v_row->>'dueDate')::date;
          if v_due < v_inv_date then
            v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', 'dueDate', 'The due date is before the invoice date.');
          end if;
        elsif v_party_term is not null then
          select v_inv_date + coalesce(pt.due_days, 0) into v_due from mfin.payment_term pt where pt.id = v_party_term;
        end if;
        v_due := coalesce(v_due, v_inv_date);
      end if;
      select id into v_proj from mfin.project where organization_id = v_org and project_code = 'GENERAL' and status = 'ACTIVE'
      order by created_at limit 1;
      if v_proj is null then
        v_issues := v_issues || mfin.fn_mfin_import_issue('UNRESOLVED_REFERENCE', null, 'The organization has no GENERAL project. Run MFIN setup first.');
      end if;
      if v_chart is not null and not p_dry_run then v_ob_acct := mfin.fn_mfin_ensure_opening_equity_account(v_le, v_actor); end if;
    end if;

    -- ── Already in the tenant? ────────────────────────────────────────────────
    if v_key is not null and (
         (v_entity = 'customer' and exists (select 1 from mfin.customer where organization_id = v_org and upper(customer_code) = upper(v_key)))
      or (v_entity = 'vendor'   and exists (select 1 from mfin.vendor   where organization_id = v_org and upper(vendor_code)   = upper(v_key)))
      or (v_entity = 'project'  and exists (select 1 from mfin.project  where organization_id = v_org and upper(project_code)  = upper(v_key)))
      or (v_entity = 'account'  and v_chart is not null
                                and exists (select 1 from mfin.account where chart_of_accounts_id = v_chart and upper(account_code) = upper(v_key)))
      or (v_entity = 'open-ar'  and v_customer is not null
                                and exists (select 1 from mfin.ar_invoice i join mfin.ar_invoice_line l on l.ar_invoice_id = i.id
                                            where i.customer_id = v_customer and i.status_code <> 'VOID'
                                              and l.description = 'Opening balance — ' || v_key))
      or (v_entity = 'open-ap'  and v_vendor is not null
                                and exists (select 1 from mfin.ap_invoice i where i.vendor_id = v_vendor and i.status_code <> 'VOID'
                                              and upper(i.vendor_invoice_number) = upper(v_key)))) then
      v_issues := v_issues || mfin.fn_mfin_import_issue('DUPLICATE_IN_TENANT', case when v_entity like 'open-%' then 'reference' else 'code' end,
        format('"%s" already exists in this organization. Import creates records; it never overwrites one.', v_key));
    end if;

    v_active := coalesce(mfin.fn_mfin_import_bool(v_row->>'active'), true);
    v_new := null;

    -- ── Verdict, then the write in its own subtransaction ─────────────────────
    if jsonb_array_length(v_issues) > 0 then
      v_status := 'REJECTED';
      v_rejected := v_rejected + 1;
    elsif p_dry_run then
      v_status := 'VALID';
      v_valid := v_valid + 1;
      if v_entity = 'account' then
        v_new_codes := v_new_codes || jsonb_build_object(v_chart::text || ':' || upper(v_key), gen_random_uuid());
      end if;
    else
      begin
        if v_entity = 'customer' then
          insert into mfin.customer (organization_id, legal_entity_id, customer_code, customer_name, legal_name,
                                     customer_description, billing_email, tax_identifier, primary_contact_name,
                                     primary_contact_email, primary_contact_phone, address_line_1, postal_code,
                                     default_currency_code, payment_term_id, receivable_account_id, status, created_by, updated_by)
          values (v_org, v_le, v_key, v_row->>'name', v_row->>'legalName', v_row->>'description', v_row->>'billingEmail',
                  v_row->>'taxIdentifier', v_row->>'primaryContactName', v_row->>'primaryContactEmail',
                  v_row->>'primaryContactPhone', v_row->>'addressLine1', v_row->>'postalCode',
                  v_ccy, v_term, v_ctrl, case when v_active then 'ACTIVE' else 'INACTIVE' end, v_actor, v_actor)
          returning id into v_new;
        elsif v_entity = 'vendor' then
          insert into mfin.vendor (organization_id, legal_entity_id, vendor_code, vendor_name, legal_name,
                                   vendor_description, vendor_email, tax_identifier, primary_contact_name,
                                   primary_contact_email, primary_contact_phone, address_line_1, postal_code,
                                   default_currency_code, payment_term_id, payable_account_id, is_1099, w9_status,
                                   status, created_by, updated_by)
          values (v_org, v_le, v_key, v_row->>'name', v_row->>'legalName', v_row->>'description', v_row->>'vendorEmail',
                  v_row->>'taxIdentifier', v_row->>'primaryContactName', v_row->>'primaryContactEmail',
                  v_row->>'primaryContactPhone', v_row->>'addressLine1', v_row->>'postalCode',
                  v_ccy, v_term, v_ctrl, coalesce(mfin.fn_mfin_import_bool(v_row->>'is1099'), false), 'NOT_REQUIRED',
                  case when v_active then 'ACTIVE' else 'INACTIVE' end, v_actor, v_actor)
          returning id into v_new;
        elsif v_entity = 'project' then
          v_start := (v_row->>'startDate')::date;
          v_end := (v_row->>'endDate')::date;
          if v_start is not null and v_end is not null and v_end < v_start then
            raise exception 'The end date is before the start date.';
          end if;
          insert into mfin.project (organization_id, legal_entity_id, customer_id, project_code, project_name,
                                    payment_term_id, billing_currency_code, start_date, end_date, status, created_by, updated_by)
          values (v_org, v_le, v_customer, v_key, v_row->>'name', v_term, v_ccy, v_start, v_end,
                  case when v_active then 'ACTIVE' else 'INACTIVE' end, v_actor, v_actor)
          returning id into v_new;
        elsif v_entity = 'open-ar' then
          -- Through the reviewed create RPC (its own privilege and tenant checks),
          -- one line crediting 3900 Opening Balance Equity, posted at once so a
          -- posting failure fails THIS row rather than the whole file at commit.
          v_new := mfin.fn_mfin_create_ar_invoice(
            jsonb_build_object('legalEntityId', v_le, 'customerId', v_customer, 'accountingBookId', v_book,
              'accountingPeriodId', v_period, 'paymentTermId', coalesce(v_party_term, v_term),
              'invoiceDate', v_gl_date, 'dueDate', greatest(v_due, v_gl_date),
              'transactionCurrencyCode', upper(coalesce(v_row->>'currencyCode', v_party_ccy, v_le_ccy))),
            jsonb_build_array(jsonb_build_object('description', 'Opening balance — ' || v_key
                || case when v_gl_date <> v_inv_date then ' (dated ' || v_inv_date || ')' else '' end,
              'quantity', '1', 'unitPrice', v_row->>'amount', 'taxAmount', '0',
              'projectId', v_proj, 'revenueAccountId', v_ob_acct)));
          perform mfin.fn_mfin_post_document('AR_INVOICE', v_new);
        elsif v_entity = 'open-ap' then
          v_new := mfin.fn_mfin_create_ap_invoice(
            jsonb_build_object('legalEntityId', v_le, 'vendorId', v_vendor, 'accountingBookId', v_book,
              'accountingPeriodId', v_period, 'paymentTermId', coalesce(v_party_term, v_term),
              'vendorInvoiceNumber', v_key, 'invoiceDate', v_gl_date, 'dueDate', greatest(v_due, v_gl_date),
              'transactionCurrencyCode', upper(coalesce(v_row->>'currencyCode', v_party_ccy, v_le_ccy))),
            jsonb_build_array(jsonb_build_object('description', 'Opening balance — ' || v_key
                || case when v_gl_date <> v_inv_date then ' (dated ' || v_inv_date || ')' else '' end,
              'quantity', '1', 'unitPrice', v_row->>'amount', 'taxAmount', '0',
              'projectId', v_proj, 'expenseOrAssetAccountId', v_ob_acct)));
          perform mfin.fn_mfin_post_document('AP_INVOICE', v_new);
        else
          insert into mfin.account (chart_of_accounts_id, parent_account_id, account_code, account_name, account_type_code,
                                    normal_balance_code, allow_posting, allow_manual_posting, status, created_by, updated_by)
          values (v_chart, v_parent, v_key, v_row->>'name', v_type, v_normal,
                  coalesce(mfin.fn_mfin_import_bool(v_row->>'allowPosting'), true),
                  coalesce(mfin.fn_mfin_import_bool(v_row->>'allowPosting'), true),
                  case when v_active then 'ACTIVE' else 'INACTIVE' end, v_actor, v_actor)
          returning id into v_new;
          v_new_codes := v_new_codes || jsonb_build_object(v_chart::text || ':' || upper(v_key), v_new);
        end if;
        v_status := 'CREATED';
        v_created := v_created + 1;
      exception when others then
        v_status := 'FAILED';
        v_failed := v_failed + 1;
        v_new := null;
        v_issues := jsonb_build_array(mfin.fn_mfin_import_issue('WRITE_FAILED', null, sqlerrm));
      end;
    end if;

    if not p_dry_run then
      insert into mfin.import_row (import_job_id, row_number, row_key, status_code, issues, created_record_id, payload)
      values (v_job, v_item.ordinality, v_key, v_status, v_issues, v_new, v_row);
    end if;
    v_out := v_out || jsonb_build_array(jsonb_build_object('rowNumber', v_item.ordinality, 'key', v_key,
               'status', v_status, 'issues', v_issues, 'recordId', v_new));
  end loop;

  if not p_dry_run then
    update mfin.import_job
       set created_rows = v_created, rejected_rows = v_rejected, failed_rows = v_failed,
           status_code = case when v_created = 0 then 'NOTHING_IMPORTED'
                              when v_rejected + v_failed > 0 then 'COMPLETED_WITH_ERRORS' else 'COMPLETED' end
     where id = v_job;
  end if;

  return jsonb_build_object('jobId', v_job, 'entity', v_entity, 'dryRun', p_dry_run, 'total', v_row_count,
    'created', v_created, 'valid', v_valid, 'rejected', v_rejected, 'failed', v_failed, 'rows', v_out);
end $function$

