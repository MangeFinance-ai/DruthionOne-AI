-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930234000  —  MFIN IMPORT: server-side, durable, tenant-safe
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- THE GAP
--   The Import screen (IMPORT-1) validated in the browser and wrote row by row
--   through the party gateways. Three things made it unusable in production:
--     · the page was never registered (20260925100000 not applied, and its grant
--       names a role code, SYSTEM_ADMINISTRATOR, that does not exist live);
--     · a customer/vendor import sends legal_entity_id, payment_term_id and the
--       control account as NULL — all NOT NULL — so every row failed with 23502;
--     · history lived in browser memory and the browser's verdict was the only
--       one: nothing re-checked it on the server.
--
-- WHAT THIS DOES
--   PART 1  Registers MFIN_ADM_IMPORT (/mfin/administration/import) under
--           Administration → Accounting Setup, and grants it to EXACTLY the
--           roles/users that already hold Chart of Accounts (mirrored privilege
--           by privilege). New tenants get it from onboarding, which grants every
--           active MFIN interface. Supersedes 20260925100000 (either order works).
--   PART 2  mfin.import_job / mfin.import_row — durable history, RLS read under
--           MFIN_ADM_IMPORT READ, no client writes.
--   PART 3  fn_mfin_import_run(entity, file name, rows, dry run) — ONE call per
--           file. Every row is re-validated on the server (required, length,
--           boolean/date parsing, duplicates in file and in tenant, references)
--           and written in its own subtransaction, so one bad row never loses
--           the others. Defaults a spreadsheet cannot know are filled from the
--           tenant: its legal entity, functional currency, default payment term
--           (NET30) and control accounts (1100 receivable / 2000 payable).
--           Entities: customer, vendor, project, account (chart of accounts,
--           parents resolved by code, in file order).
--           Requires CREATE on MFIN_ADM_IMPORT AND on the entity's own screen
--           (MFIN_MI_CUSTOMER / MFIN_MO_VENDOR / MFIN_ADM_PROJECT / MFIN_ADM_COA):
--           nobody can import what they could not create by hand.
--           Serialised per organization with an advisory lock (codes have no
--           unique index to lean on).
--
-- APPLY:    after 20260930233000, as postgres
-- ROLLBACK: supabase/rollbacks/20260930234000_mfin_import_rollback.sql
-- VERIFY:   supabase/probes/mfin_import_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

do $pre$
begin
  if current_user <> 'postgres' then raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %.', current_user; end if;
  if to_regprocedure('mfin.fn_mfin_write_org(text,text)') is null then
    raise exception 'PREFLIGHT P1 FAILED: apply 20260930233000 first.';
  end if;
  if not exists (select 1 from admin.application_interface ai join admin.application a on a.application_id = ai.application_id
                 where a.application_code = 'MFIN' and ai.interface_code = 'MFIN_ADM_GRP_ACCOUNTING' and ai.status) then
    raise exception 'PREFLIGHT P2 FAILED: MFIN Administration → Accounting Setup group (MFIN_ADM_GRP_ACCOUNTING) is missing.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_ADM_COA' and status) then
    raise exception 'PREFLIGHT P3 FAILED: MFIN_ADM_COA is missing; its grants are what the import page mirrors.';
  end if;
  raise notice 'PREFLIGHT PASSED.';
end $pre$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — the page, and who may open it
-- ═══════════════════════════════════════════════════════════════════════════════
do $reg$
declare v_app bigint; v_module bigint; v_group bigint;
begin
  select ai.application_id, ai.module_id, ai.interface_id into v_app, v_module, v_group
  from admin.application_interface ai join admin.application a on a.application_id = ai.application_id
  where a.application_code = 'MFIN' and ai.interface_code = 'MFIN_ADM_GRP_ACCOUNTING' and ai.status limit 1;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
     interface_type, route, component_key, is_navigable, display_order, status)
  select v_app, v_module, v_group, 'MFIN_ADM_IMPORT', 'Import',
         'Bring customers, vendors, projects and accounts in from a spreadsheet.',
         'PAGE', '/mfin/administration/import', 'mfin.administration.import', true, 60, true
  where not exists (select 1 from admin.application_interface where interface_code = 'MFIN_ADM_IMPORT');

  update admin.application_interface
     set application_id = v_app, module_id = v_module, parent_interface_id = v_group, interface_name = 'Import',
         interface_description = 'Bring customers, vendors, projects and accounts in from a spreadsheet.',
         interface_type = 'PAGE', route = '/mfin/administration/import', component_key = 'mfin.administration.import',
         is_navigable = true, display_order = 60, status = true
   where interface_code = 'MFIN_ADM_IMPORT';
end $reg$;

-- Mirror Chart of Accounts: every role that holds a privilege on MFIN_ADM_COA gets
-- the same privilege on MFIN_ADM_IMPORT, and every user who holds that role on
-- MFIN_ADM_COA in an organization holds it on MFIN_ADM_IMPORT there too.
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select distinct rip.role_id, imp.interface_id, rip.privilege_id, rip.effect, true
from admin.role_interface_privilege rip
join admin.application_interface coa on coa.interface_id = rip.interface_id and coa.interface_code = 'MFIN_ADM_COA'
cross join admin.application_interface imp
where imp.interface_code = 'MFIN_ADM_IMPORT' and rip.status
  and not exists (select 1 from admin.role_interface_privilege x
                  where x.role_id = rip.role_id and x.interface_id = imp.interface_id and x.privilege_id = rip.privilege_id);

-- A re-apply after the rollback (which deactivates rather than deletes) re-activates.
update admin.role_interface_privilege rip set status = true
from admin.application_interface imp
where imp.interface_id = rip.interface_id and imp.interface_code = 'MFIN_ADM_IMPORT' and not rip.status
  and exists (select 1 from admin.role_interface_privilege c join admin.application_interface coa on coa.interface_id = c.interface_id
              where coa.interface_code = 'MFIN_ADM_COA' and c.status and c.role_id = rip.role_id and c.privilege_id = rip.privilege_id);
update admin.user_role ur set status = true
from admin.application_interface imp
where imp.interface_id = ur.interface_id and imp.interface_code = 'MFIN_ADM_IMPORT' and not ur.status
  and exists (select 1 from admin.user_role c join admin.application_interface coa on coa.interface_id = c.interface_id
              where coa.interface_code = 'MFIN_ADM_COA' and c.status and c.user_id = ur.user_id and c.role_id = ur.role_id
                and c.organization_id = ur.organization_id);

insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
select distinct ur.user_id, ur.role_id, ur.organization_id, imp.application_id, imp.module_id, imp.interface_id, true
from admin.user_role ur
join admin.application_interface coa on coa.interface_id = ur.interface_id and coa.interface_code = 'MFIN_ADM_COA'
cross join admin.application_interface imp
where imp.interface_code = 'MFIN_ADM_IMPORT' and ur.status
  and not exists (select 1 from admin.user_role x
                  where x.user_id = ur.user_id and x.role_id = ur.role_id and x.organization_id = ur.organization_id
                    and x.interface_id = imp.interface_id);

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — durable history
-- ═══════════════════════════════════════════════════════════════════════════════
create table if not exists mfin.import_job (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  entity_code text not null check (entity_code in ('customer','vendor','project','account')),
  file_name text,
  status_code text not null check (status_code in ('COMPLETED','COMPLETED_WITH_ERRORS','NOTHING_IMPORTED')),
  total_rows integer not null default 0,
  created_rows integer not null default 0,
  rejected_rows integer not null default 0,
  failed_rows integer not null default 0,
  created_at timestamptz not null default now(),
  created_by uuid not null
);
create index if not exists import_job_org_idx on mfin.import_job (organization_id, created_at desc);

create table if not exists mfin.import_row (
  id uuid primary key default gen_random_uuid(),
  import_job_id uuid not null references mfin.import_job(id),
  row_number integer not null,
  row_key text,
  status_code text not null check (status_code in ('CREATED','REJECTED','FAILED')),
  issues jsonb not null default '[]'::jsonb,
  created_record_id uuid,
  payload jsonb not null default '{}'::jsonb
);
create index if not exists import_row_job_idx on mfin.import_row (import_job_id, row_number);

alter table mfin.import_job enable row level security;
alter table mfin.import_row enable row level security;
drop policy if exists mfin_import_job_select on mfin.import_job;
create policy mfin_import_job_select on mfin.import_job for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_IMPORT'], 'READ'));
drop policy if exists mfin_import_row_select on mfin.import_row;
create policy mfin_import_row_select on mfin.import_row for select to authenticated
  using (exists (select 1 from mfin.import_job j where j.id = import_job_id
                 and admin.fn_has_interface_privilege_in_org(j.organization_id, array['MFIN_ADM_IMPORT'], 'READ')));

do $grants$
declare t text;
begin
  foreach t in array array['mfin.import_job','mfin.import_row'] loop
    execute format('revoke all on %s from public', t);
    if exists (select 1 from pg_roles where rolname = 'anon') then execute format('revoke all on %s from anon', t); end if;
    if exists (select 1 from pg_roles where rolname = 'authenticated') then
      execute format('revoke all on %s from authenticated', t);
      execute format('grant select on %s to authenticated', t);
    end if;
    if exists (select 1 from pg_roles where rolname = 'service_role') then execute format('grant all on %s to service_role', t); end if;
  end loop;
end $grants$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — the run
-- ═══════════════════════════════════════════════════════════════════════════════

-- The field contract, per entity: key, required, max length, kind.
-- kind: text | code | boolean | date | reference
create or replace function mfin.fn_mfin_import_field_spec(p_entity text)
returns table (field_key text, required boolean, max_length integer, kind text)
language sql
immutable
as $$
  select f.k, f.r, f.m, f.t from (values
    ('customer','code',true,50,'code'), ('customer','name',true,200,'text'), ('customer','legalName',false,200,'text'),
    ('customer','description',false,500,'text'), ('customer','billingEmail',false,255,'text'),
    ('customer','taxIdentifier',false,60,'text'), ('customer','primaryContactName',false,150,'text'),
    ('customer','primaryContactEmail',false,255,'text'), ('customer','primaryContactPhone',false,50,'text'),
    ('customer','addressLine1',false,200,'text'), ('customer','postalCode',false,30,'text'),
    ('customer','paymentTermCode',false,50,'reference'), ('customer','currencyCode',false,3,'reference'),
    ('customer','legalEntityCode',false,50,'reference'), ('customer','active',false,null,'boolean'),

    ('vendor','code',true,50,'code'), ('vendor','name',true,200,'text'), ('vendor','legalName',false,200,'text'),
    ('vendor','description',false,500,'text'), ('vendor','vendorEmail',false,255,'text'),
    ('vendor','taxIdentifier',false,60,'text'), ('vendor','primaryContactName',false,150,'text'),
    ('vendor','primaryContactEmail',false,255,'text'), ('vendor','primaryContactPhone',false,50,'text'),
    ('vendor','addressLine1',false,200,'text'), ('vendor','postalCode',false,30,'text'),
    ('vendor','paymentTermCode',false,50,'reference'), ('vendor','currencyCode',false,3,'reference'),
    ('vendor','legalEntityCode',false,50,'reference'), ('vendor','is1099',false,null,'boolean'),
    ('vendor','active',false,null,'boolean'),

    ('project','code',true,50,'code'), ('project','name',true,200,'text'),
    ('project','customerCode',false,50,'reference'), ('project','paymentTermCode',false,50,'reference'),
    ('project','currencyCode',false,3,'reference'), ('project','legalEntityCode',false,50,'reference'),
    ('project','startDate',false,null,'date'), ('project','endDate',false,null,'date'),
    ('project','active',false,null,'boolean'),

    ('account','code',true,30,'code'), ('account','name',true,200,'text'),
    ('account','type',true,40,'reference'), ('account','parentCode',false,30,'reference'),
    ('account','normalBalance',false,6,'reference'), ('account','allowPosting',false,null,'boolean'),
    ('account','legalEntityCode',false,50,'reference'), ('account','active',false,null,'boolean')
  ) as f(e, k, r, m, t)
  where f.e = p_entity
$$;

create or replace function mfin.fn_mfin_import_bool(p text)
returns boolean
language sql
immutable
as $$
  select case
    when p is null or btrim(p) = '' then null
    when lower(btrim(p)) in ('true','t','yes','y','1','active') then true
    when lower(btrim(p)) in ('false','f','no','n','0','inactive') then false
  end
$$;

create or replace function mfin.fn_mfin_import_issue(p_code text, p_field text, p_message text)
returns jsonb
language sql
immutable
as $$ select jsonb_build_object('code', p_code, 'fieldKey', p_field, 'message', p_message) $$;

create or replace function mfin.fn_mfin_import_run(
  p_entity text, p_file_name text, p_rows jsonb, p_dry_run boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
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
begin
  -- ── Who may ─────────────────────────────────────────────────────────────────
  v_screen := case v_entity when 'customer' then 'MFIN_MI_CUSTOMER' when 'vendor' then 'MFIN_MO_VENDOR'
                            when 'project' then 'MFIN_ADM_PROJECT' when 'account' then 'MFIN_ADM_COA' end;
  if v_screen is null then
    raise exception 'Unknown import type "%". Supported: customer, vendor, project, account.', p_entity
      using errcode = 'invalid_parameter_value';
  end if;
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'CREATE');
  if not admin.fn_has_interface_privilege_in_org(v_org, array[v_screen], 'CREATE') then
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
    v_key := v_row->>'code';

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
      if f.kind = 'date' and v_val !~ '^\d{4}-\d{2}-\d{2}$' then
        v_issues := v_issues || mfin.fn_mfin_import_issue('INVALID_VALUE', f.field_key,
          format('%s must be a date written YYYY-MM-DD: "%s".', f.field_key, v_val));
      end if;
    end loop;

    -- ── Duplicates ────────────────────────────────────────────────────────────
    if v_key is not null then
      if upper(v_key) = any(v_seen) then
        v_issues := v_issues || mfin.fn_mfin_import_issue('DUPLICATE_IN_FILE', 'code',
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

    if v_entity in ('customer','vendor','project') and v_term is null and not (v_row ? 'paymentTermCode') then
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

    -- ── Already in the tenant? ────────────────────────────────────────────────
    if v_key is not null and (
         (v_entity = 'customer' and exists (select 1 from mfin.customer where organization_id = v_org and upper(customer_code) = upper(v_key)))
      or (v_entity = 'vendor'   and exists (select 1 from mfin.vendor   where organization_id = v_org and upper(vendor_code)   = upper(v_key)))
      or (v_entity = 'project'  and exists (select 1 from mfin.project  where organization_id = v_org and upper(project_code)  = upper(v_key)))
      or (v_entity = 'account'  and v_chart is not null
                                and exists (select 1 from mfin.account where chart_of_accounts_id = v_chart and upper(account_code) = upper(v_key)))) then
      v_issues := v_issues || mfin.fn_mfin_import_issue('DUPLICATE_IN_TENANT', 'code',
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
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — ACLs and post-conditions
-- ═══════════════════════════════════════════════════════════════════════════════
do $acl$
declare v_sig text; v_role text;
begin
  foreach v_sig in array array['mfin.fn_mfin_import_field_spec(text)', 'mfin.fn_mfin_import_bool(text)',
                               'mfin.fn_mfin_import_issue(text,text,text)'] loop
    execute format('revoke all on function %s from public', v_sig);
    foreach v_role in array array['anon','authenticated'] loop
      if exists (select 1 from pg_roles where rolname = v_role) then execute format('revoke all on function %s from %I', v_sig, v_role); end if;
    end loop;
  end loop;
  execute 'revoke all on function mfin.fn_mfin_import_run(text,text,jsonb,boolean) from public';
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function mfin.fn_mfin_import_run(text,text,jsonb,boolean) from anon';
  end if;
  foreach v_role in array array['authenticated','service_role'] loop
    if exists (select 1 from pg_roles where rolname = v_role) then
      execute format('grant execute on function mfin.fn_mfin_import_run(text,text,jsonb,boolean) to %I', v_role);
    end if;
  end loop;
end $acl$;

do $post$
begin
  if (select count(*) from admin.application_interface where interface_code = 'MFIN_ADM_IMPORT' and status
        and route = '/mfin/administration/import' and component_key = 'mfin.administration.import') <> 1 then
    raise exception 'POST Q1 FAILED: MFIN_ADM_IMPORT is not registered exactly once.';
  end if;
  if exists (select rip.role_id, rip.privilege_id from admin.role_interface_privilege rip
             join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ADM_COA'
             where rip.status
             except
             select rip.role_id, rip.privilege_id from admin.role_interface_privilege rip
             join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ADM_IMPORT') then
    raise exception 'POST Q2 FAILED: a Chart of Accounts grant was not mirrored onto Import.';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated')
     and (has_table_privilege('authenticated', 'mfin.import_job', 'INSERT')
          or has_function_privilege('authenticated', 'mfin.fn_mfin_import_field_spec(text)', 'EXECUTE')
          or not has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'EXECUTE')) then
    raise exception 'POST Q3 FAILED: ACLs.';
  end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
