-- PROPOSED. Tax forms, file 1 of 3: where tax forms live and every way they change. Records itself as 20261111093000 (name tax_forms_store).
-- Apply BEFORE the app deploy and before 20261111094000_tax_forms_navigation (the menu rows). Until the menu rows exist no one holds a privilege on
-- MFIN_TAX_FORMS or WFO_MY_TAX_FORMS, so every function below refuses: applying this file early changes nothing anyone can see.
--
--   wfo.wfo_tax_form             one row per employee, form and tax year (one live row; a withdrawn form keeps its row and the new version points to it)
--   wfo.wfo_tax_form_attachment  proofs an employee attaches to a declaration (Form 12BB)
--   wfo.wfo_tax_form_event       who did what and when, for the history in both screens
--   wfo.wfo_tax_form_download_log one row per file opened
--   storage bucket wfo-tax-forms private, 10 MB, PDF / PNG / JPEG; path <org>/<employee_id>/<forms|proofs>/<file>; no UPDATE and no DELETE policy
--
-- Forms: employer forms IN_FORM16_A, IN_FORM16_B, IN_FORM12BA, US_W2 (uploaded PDFs, status prepared -> issued -> withdrawn);
--        employee declarations IN_FORM12BB, US_W4 (answers as jsonb, status draft -> submitted -> approved | returned; an approved one can be reopened).
-- The organization's country (admin.organization.country_id -> admin.country.country_code) decides which family applies: IN or US. Any other country is refused.
--
-- Who: MFIN_TAX_FORMS  READ (list, detail), CREATE (upload), PUBLISH (issue, withdraw), APPROVE (approve or return a declaration), DOWNLOAD (open a file)
--      WFO_MY_TAX_FORMS READ (own list and detail), UPDATE (own declaration and proofs), DOWNLOAD (own issued forms and own proofs)
-- Every client-callable function is SECURITY DEFINER with a fixed search_path, rechecks the session, the forced password change, the active organization
-- and the privilege, and is granted to authenticated only. The tables have RLS on and no table grants: the functions are the only way in.
-- An employee never sees another person's form; a manager sees none; payroll cannot edit a declaration, only approve or return it, and never its own.
-- PAN is never returned whole: pan_last4 only, as People > Compensation does.
--
-- Rollback: rollbacks/20261111093000_tax_forms_store_PROPOSED_rollback.sql (refuses while any form row exists, unless its override line is uncommented).

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261111093000') then
    raise exception 'TAX_FORMS_STORE_DRIFT: ledger row 20261111093000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_tax_form') is not null or to_regclass('wfo.wfo_tax_form_attachment') is not null
     or to_regclass('wfo.wfo_tax_form_event') is not null or to_regclass('wfo.wfo_tax_form_download_log') is not null then
    raise exception 'TAX_FORMS_STORE_DRIFT: a wfo_tax_form table already exists. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc where pronamespace = 'wfo'::regnamespace and (proname like 'fn_tax_form%' or proname like 'fn_wfo_%tax_form%' or proname like 'fn_wfo_%tax_declaration%')) then
    raise exception 'TAX_FORMS_STORE_DRIFT: a tax form function already exists. Nothing was changed.';
  end if;
  if exists (select 1 from storage.buckets where id = 'wfo-tax-forms' or name = 'wfo-tax-forms') then
    raise exception 'TAX_FORMS_STORE_DRIFT: storage bucket wfo-tax-forms already exists. Nothing was changed.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname in ('wfo_tax_forms_insert', 'wfo_tax_forms_select')) then
    raise exception 'TAX_FORMS_STORE_DRIFT: a wfo_tax_forms storage policy already exists. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_current_employee_id()') is null
     or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint, text[], text)') is null
     or to_regprocedure('storage.foldername(text)') is null then
    raise exception 'TAX_FORMS_STORE_DRIFT: a required function (fn_current_employee_id, fn_caller_organization_id, fn_session_must_change_password, fn_auth_user_is_active, fn_has_interface_privilege_in_org or storage.foldername) is missing. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_employee') is null or to_regclass('wfo.wfo_employee_tax_profile') is null or to_regclass('admin.country') is null then
    raise exception 'TAX_FORMS_STORE_DRIFT: wfo.wfo_employee, wfo.wfo_employee_tax_profile or admin.country is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'organization' and column_name = 'country_id') then
    raise exception 'TAX_FORMS_STORE_DRIFT: admin.organization.country_id is missing. Nothing was changed.';
  end if;
  if (select count(*) from admin.privilege where privilege_code in ('READ', 'CREATE', 'UPDATE', 'APPROVE', 'PUBLISH', 'DOWNLOAD') and status = true) <> 6 then
    raise exception 'TAX_FORMS_STORE_DRIFT: one of the privileges READ, CREATE, UPDATE, APPROVE, PUBLISH, DOWNLOAD is missing or inactive. Nothing was changed.';
  end if;
end $preflight$;

-- ============================================================================
-- PART 1: tables
-- ============================================================================
create table wfo.wfo_tax_form (
  tax_form_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id) on delete cascade,
  employee_id uuid not null references wfo.wfo_employee (employee_id) on delete cascade,
  form_code text not null,
  tax_year text not null,
  origin text not null,
  status text not null,
  answers jsonb,
  object_path text unique,
  file_name text,
  file_size bigint,
  version integer not null default 1,
  supersedes_id uuid references wfo.wfo_tax_form (tax_form_id) on delete set null,
  return_reason text,
  withdraw_reason text,
  submitted_at timestamptz,
  submitted_by_auth_user_id uuid,
  decided_at timestamptz,
  decided_by_auth_user_id uuid,
  issued_at timestamptz,
  issued_by_auth_user_id uuid,
  withdrawn_at timestamptz,
  withdrawn_by_auth_user_id uuid,
  created_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  updated_at timestamptz not null default now(),
  updated_by_auth_user_id uuid,
  constraint wfo_tax_form_code_check check (form_code in ('IN_FORM16_A', 'IN_FORM16_B', 'IN_FORM12BA', 'IN_FORM12BB', 'US_W2', 'US_W4')),
  constraint wfo_tax_form_year_check check (tax_year ~ '^[0-9]{4}(-[0-9]{2})?$'),
  constraint wfo_tax_form_version_check check (version >= 1),
  constraint wfo_tax_form_answers_check check (answers is null or (jsonb_typeof(answers) = 'object' and octet_length(answers::text) <= 20000)),
  constraint wfo_tax_form_kind_check check (
    (form_code in ('IN_FORM12BB', 'US_W4') and origin = 'employee' and status in ('draft', 'submitted', 'returned', 'approved') and object_path is null)
    or (form_code in ('IN_FORM16_A', 'IN_FORM16_B', 'IN_FORM12BA', 'US_W2') and origin in ('uploaded', 'generated') and status in ('prepared', 'issued', 'withdrawn')
        and object_path is not null and answers is null)),
  constraint wfo_tax_form_return_reason_check check (status <> 'returned' or nullif(btrim(return_reason), '') is not null),
  constraint wfo_tax_form_withdraw_reason_check check (status <> 'withdrawn' or nullif(btrim(withdraw_reason), '') is not null)
);
create unique index wfo_tax_form_one_live_idx on wfo.wfo_tax_form (employee_id, form_code, tax_year) where status <> 'withdrawn';
create index wfo_tax_form_org_year_idx on wfo.wfo_tax_form (organization_id, tax_year);

create table wfo.wfo_tax_form_attachment (
  attachment_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id) on delete cascade,
  tax_form_id uuid not null references wfo.wfo_tax_form (tax_form_id) on delete cascade,
  section text not null,
  object_path text not null unique,
  file_name text not null,
  file_size bigint,
  created_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  constraint wfo_tax_form_attachment_section_check check (section ~ '^[a-z0-9_]{1,40}$')
);
create index wfo_tax_form_attachment_form_idx on wfo.wfo_tax_form_attachment (tax_form_id);

create table wfo.wfo_tax_form_event (
  event_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id) on delete cascade,
  tax_form_id uuid not null references wfo.wfo_tax_form (tax_form_id) on delete cascade,
  action text not null,
  reason text,
  actor_auth_user_id uuid,
  created_at timestamptz not null default now(),
  constraint wfo_tax_form_event_action_check check (action in ('uploaded', 'replaced', 'issued', 'withdrawn', 'saved', 'submitted', 'approved', 'returned', 'reopened', 'proof_added', 'proof_removed'))
);
create index wfo_tax_form_event_form_idx on wfo.wfo_tax_form_event (tax_form_id, created_at);

create table wfo.wfo_tax_form_download_log (
  log_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id) on delete cascade,
  tax_form_id uuid references wfo.wfo_tax_form (tax_form_id) on delete cascade,
  attachment_id uuid references wfo.wfo_tax_form_attachment (attachment_id) on delete cascade,
  access text not null check (access in ('employee', 'payroll')),
  actor_auth_user_id uuid not null,
  created_at timestamptz not null default now()
);
create index wfo_tax_form_download_log_form_idx on wfo.wfo_tax_form_download_log (tax_form_id);

alter table wfo.wfo_tax_form enable row level security;
alter table wfo.wfo_tax_form_attachment enable row level security;
alter table wfo.wfo_tax_form_event enable row level security;
alter table wfo.wfo_tax_form_download_log enable row level security;
revoke all on table wfo.wfo_tax_form, wfo.wfo_tax_form_attachment, wfo.wfo_tax_form_event, wfo.wfo_tax_form_download_log from public, anon, authenticated;

-- ============================================================================
-- PART 2: internal helpers (granted to no one)
-- ============================================================================

-- The session checks every function starts with. Returns the active organization.
create or replace function wfo.fn_tax_form_session()
returns bigint
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then
    raise exception 'No active organization is selected.' using errcode = '42501';
  end if;
  return v_org;
end;
$function$;
revoke all on function wfo.fn_tax_form_session() from public, anon, authenticated;

-- 'IN', 'US' or null: the organization's country, which decides the form family.
create or replace function wfo.fn_tax_form_country(p_org bigint)
returns text
language sql
stable
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
  select upper(c.country_code) from admin.organization o join admin.country c on c.country_id = o.country_id where o.organization_id = p_org;
$function$;
revoke all on function wfo.fn_tax_form_country(bigint) from public, anon, authenticated;

-- Refuses a form that does not belong to the organization's country, or a tax year in the wrong shape for it.
create or replace function wfo.fn_tax_form_check_code_year(p_org bigint, p_code text, p_year text)
returns void
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_country text := wfo.fn_tax_form_country(p_org);
  v_start integer;
begin
  if v_country is null or v_country not in ('IN', 'US') then
    raise exception 'Tax forms need the organization''s country to be India or the United States. Set it in Administration > Organizations.' using errcode = '23514';
  end if;
  if p_code is null or p_code not in ('IN_FORM16_A', 'IN_FORM16_B', 'IN_FORM12BA', 'IN_FORM12BB', 'US_W2', 'US_W4') then
    raise exception 'That is not a known tax form.' using errcode = '22023';
  end if;
  if left(p_code, 2) <> v_country then
    raise exception 'That form is for another country than this organization''s.' using errcode = '23514';
  end if;
  if v_country = 'IN' then
    if p_year is null or p_year !~ '^[0-9]{4}-[0-9]{2}$' then
      raise exception 'An Indian tax year is written like 2025-26.' using errcode = '22023';
    end if;
    v_start := left(p_year, 4)::integer;
    if right(p_year, 2)::integer <> (v_start + 1) % 100 then
      raise exception 'An Indian tax year runs April to March, so 2025 is followed by 26 (2025-26).' using errcode = '22023';
    end if;
  else
    if p_year is null or p_year !~ '^[0-9]{4}$' then
      raise exception 'A US tax year is written like 2025.' using errcode = '22023';
    end if;
    v_start := p_year::integer;
  end if;
  if v_start < 2000 or v_start > extract(year from now())::integer + 1 then
    raise exception 'That tax year is out of range.' using errcode = '22023';
  end if;
end;
$function$;
revoke all on function wfo.fn_tax_form_check_code_year(bigint, text, text) from public, anon, authenticated;

create or replace function wfo.fn_tax_form_log(p_form uuid, p_org bigint, p_action text, p_reason text)
returns void
language sql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
  insert into wfo.wfo_tax_form_event (organization_id, tax_form_id, action, reason, actor_auth_user_id) values (p_org, p_form, p_action, p_reason, auth.uid());
$function$;
revoke all on function wfo.fn_tax_form_log(uuid, bigint, text, text) from public, anon, authenticated;

-- A list of ids for an action on selected rows: 1 to 200, no null, no duplicate (the bulk_selected_decisions rules).
create or replace function wfo.fn_tax_form_check_ids(p_ids uuid[])
returns void
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
begin
  if p_ids is null or cardinality(p_ids) = 0 then
    raise exception 'Select at least one form.' using errcode = '23514';
  end if;
  if cardinality(p_ids) > 200 then
    raise exception 'Select at most 200 forms at a time.' using errcode = '23514';
  end if;
  if array_position(p_ids, null) is not null then
    raise exception 'The selection contains an empty id.' using errcode = '23514';
  end if;
  if (select count(distinct x) from unnest(p_ids) x) <> cardinality(p_ids) then
    raise exception 'The selection lists a form twice.' using errcode = '23514';
  end if;
end;
$function$;
revoke all on function wfo.fn_tax_form_check_ids(uuid[]) from public, anon, authenticated;

-- One row as both screens read it. Never carries PAN or answers; the detail adds answers.
create or replace function wfo.fn_tax_form_json(p wfo.wfo_tax_form)
returns jsonb
language sql
stable
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
  select jsonb_build_object(
    'tax_form_id', p.tax_form_id, 'employee_id', p.employee_id, 'form_code', p.form_code, 'tax_year', p.tax_year, 'origin', p.origin,
    'status', p.status, 'version', p.version, 'supersedes_id', p.supersedes_id, 'file_name', p.file_name, 'file_size', p.file_size,
    'has_file', p.object_path is not null, 'return_reason', p.return_reason, 'withdraw_reason', p.withdraw_reason,
    'submitted_at', p.submitted_at, 'decided_at', p.decided_at, 'issued_at', p.issued_at, 'withdrawn_at', p.withdrawn_at,
    'created_at', p.created_at, 'updated_at', p.updated_at,
    'download_count', (select count(*) from wfo.wfo_tax_form_download_log l where l.tax_form_id = p.tax_form_id and l.access = 'employee'),
    'proof_count', (select count(*) from wfo.wfo_tax_form_attachment a where a.tax_form_id = p.tax_form_id));
$function$;
revoke all on function wfo.fn_tax_form_json(wfo.wfo_tax_form) from public, anon, authenticated;

-- ============================================================================
-- PART 3: storage. The policies call these two checks, so the caller never needs a table grant.
-- ============================================================================

-- May the caller store an object at this path? <org>/<employee_id>/forms/<file> needs CREATE on MFIN_TAX_FORMS for an employee of the organization;
-- <org>/<employee_id>/proofs/<file> needs the path to be the caller's own employee folder and UPDATE on WFO_MY_TAX_FORMS.
create or replace function wfo.fn_tax_form_object_writable(p_name text)
returns boolean
language plpgsql
stable
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_parts text[] := storage.foldername(p_name);
  v_org bigint := admin.fn_caller_organization_id();
  v_emp uuid;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) or admin.fn_session_must_change_password() is not false or v_org is null then
    return false;
  end if;
  if coalesce(array_length(v_parts, 1), 0) <> 3 or v_parts[1] <> v_org::text or v_parts[2] !~ '^[0-9a-f-]{36}$' then
    return false;
  end if;
  v_emp := v_parts[2]::uuid;
  if v_parts[3] = 'forms' then
    return exists (select 1 from wfo.wfo_employee e where e.employee_id = v_emp and e.organization_id = v_org)
       and admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_TAX_FORMS'], 'CREATE');
  elsif v_parts[3] = 'proofs' then
    return v_emp is not distinct from wfo.fn_current_employee_id()
       and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TAX_FORMS'], 'UPDATE');
  end if;
  return false;
end;
$function$;
revoke all on function wfo.fn_tax_form_object_writable(text) from public, anon;
grant execute on function wfo.fn_tax_form_object_writable(text) to authenticated;

-- May the caller read (sign a link to) this object? Only while a registered row points at it:
-- payroll with DOWNLOAD on MFIN_TAX_FORMS; or the employee it belongs to, with DOWNLOAD on WFO_MY_TAX_FORMS, for an ISSUED form or their own proof.
create or replace function wfo.fn_tax_form_object_readable(p_name text)
returns boolean
language plpgsql
stable
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_emp uuid;
  v_status text;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) or admin.fn_session_must_change_password() is not false or v_org is null then
    return false;
  end if;
  select f.employee_id, f.status into v_emp, v_status from wfo.wfo_tax_form f where f.object_path = p_name and f.organization_id = v_org;
  if not found then
    select f.employee_id, 'proof' into v_emp, v_status
    from wfo.wfo_tax_form_attachment a join wfo.wfo_tax_form f on f.tax_form_id = a.tax_form_id
    where a.object_path = p_name and a.organization_id = v_org;
    if not found then
      return false;
    end if;
  end if;
  if admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_TAX_FORMS'], 'DOWNLOAD') then
    return true;
  end if;
  return v_emp is not distinct from wfo.fn_current_employee_id() and v_status in ('issued', 'proof')
     and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TAX_FORMS'], 'DOWNLOAD');
end;
$function$;
revoke all on function wfo.fn_tax_form_object_readable(text) from public, anon;
grant execute on function wfo.fn_tax_form_object_readable(text) to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('wfo-tax-forms', 'wfo-tax-forms', false, 10485760, array['application/pdf', 'image/png', 'image/jpeg']);

create policy wfo_tax_forms_insert on storage.objects
  as permissive for insert to authenticated
  with check (bucket_id = 'wfo-tax-forms' and wfo.fn_tax_form_object_writable(name));

create policy wfo_tax_forms_select on storage.objects
  as permissive for select to authenticated
  using (bucket_id = 'wfo-tax-forms' and wfo.fn_tax_form_object_readable(name));
-- No UPDATE and no DELETE policy: a stored file cannot be overwritten or removed through the API. A replaced upload keeps its old object, unreferenced and unreadable.

-- ============================================================================
-- PART 4: payroll (MFIN_TAX_FORMS)
-- ============================================================================

-- The page: the organization's country, its employees (PAN as last four only) and every form of the year except declarations never submitted.
create or replace function wfo.fn_wfo_tax_forms(p_tax_year text)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_TAX_FORMS'], 'READ') then
    raise exception 'You do not have permission to view tax forms.' using errcode = '42501';
  end if;
  if p_tax_year is null or p_tax_year !~ '^[0-9]{4}(-[0-9]{2})?$' then
    raise exception 'Choose a tax year.' using errcode = '22023';
  end if;
  return jsonb_build_object(
    'country', wfo.fn_tax_form_country(v_org),
    'employees', coalesce((
      select jsonb_agg(jsonb_build_object('employee_id', e.employee_id, 'employee_number', e.employee_number,
               'employee_name', btrim(coalesce(e.first_name, '') || ' ' || coalesce(e.last_name, '')), 'employment_status', e.employment_status,
               'pan_last4', t.pan_last4) order by e.first_name, e.last_name, e.employee_number)
      from wfo.wfo_employee e left join wfo.wfo_employee_tax_profile t on t.employee_id = e.employee_id
      where e.organization_id = v_org), '[]'::jsonb),
    'forms', coalesce((
      select jsonb_agg(wfo.fn_tax_form_json(f) order by f.form_code, f.created_at)
      from wfo.wfo_tax_form f
      where f.organization_id = v_org and f.tax_year = p_tax_year
        and not (f.origin = 'employee' and f.status = 'draft' and f.submitted_at is null)), '[]'::jsonb));
end;
$function$;
revoke all on function wfo.fn_wfo_tax_forms(text) from public, anon;
grant execute on function wfo.fn_wfo_tax_forms(text) to authenticated;

-- Records a PDF the browser has already stored at <org>/<employee>/forms/<file>. A prepared (not yet issued) form for the same employee, form and year
-- is replaced; an issued one must be withdrawn first; after a withdrawal the new row is the next version and points to the withdrawn one.
create or replace function wfo.fn_wfo_register_tax_form_upload(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_emp uuid;
  v_code text;
  v_year text;
  v_path text;
  v_name text;
  v_parts text[];
  v_meta jsonb;
  v_live wfo.wfo_tax_form;
  v_prev wfo.wfo_tax_form;
  v_row wfo.wfo_tax_form;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_TAX_FORMS'], 'CREATE') then
    raise exception 'You do not have permission to upload tax forms.' using errcode = '42501';
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'The upload details are missing.' using errcode = '22023';
  end if;
  begin
    v_emp := nullif(p_payload->>'employeeId', '')::uuid;
  exception when invalid_text_representation then
    raise exception 'The employee id is not valid.' using errcode = '22023';
  end;
  v_code := p_payload->>'formCode';
  v_year := p_payload->>'taxYear';
  v_path := nullif(p_payload->>'objectPath', '');
  v_name := nullif(btrim(coalesce(p_payload->>'fileName', '')), '');
  perform wfo.fn_tax_form_check_code_year(v_org, v_code, v_year);
  if v_code not in ('IN_FORM16_A', 'IN_FORM16_B', 'IN_FORM12BA', 'US_W2') then
    raise exception 'Only an employer form (Form 16, Form 12BA or W-2) can be uploaded here.' using errcode = '23514';
  end if;
  if v_emp is null or not exists (select 1 from wfo.wfo_employee where employee_id = v_emp and organization_id = v_org) then
    raise exception 'That employee is not in your active organization.' using errcode = '42501';
  end if;
  if v_name is null or char_length(v_name) > 200 then
    raise exception 'The file needs a name of at most 200 characters.' using errcode = '22023';
  end if;
  v_parts := storage.foldername(coalesce(v_path, ''));
  if v_path is null or coalesce(array_length(v_parts, 1), 0) <> 3 or v_parts[1] <> v_org::text or v_parts[2] <> v_emp::text or v_parts[3] <> 'forms' then
    raise exception 'The stored file is not in this employee''s forms folder.' using errcode = '23514';
  end if;
  select o.metadata into v_meta from storage.objects o where o.bucket_id = 'wfo-tax-forms' and o.name = v_path;
  if not found then
    raise exception 'The file was not found in storage. Upload it again.' using errcode = 'P0002';
  end if;
  if coalesce(v_meta->>'mimetype', '') <> 'application/pdf' then
    raise exception 'A tax form must be a PDF.' using errcode = '23514';
  end if;
  if exists (select 1 from wfo.wfo_tax_form where object_path = v_path) then
    raise exception 'That stored file is already recorded.' using errcode = '23505';
  end if;

  select * into v_live from wfo.wfo_tax_form
  where employee_id = v_emp and form_code = v_code and tax_year = v_year and status <> 'withdrawn' for update;
  if found then
    if v_live.status = 'issued' then
      raise exception 'This form is already issued. Withdraw it first, with a reason, then upload the corrected one.' using errcode = '23514';
    end if;
    update wfo.wfo_tax_form set object_path = v_path, file_name = v_name, file_size = nullif(v_meta->>'size', '')::bigint, origin = 'uploaded',
           updated_at = now(), updated_by_auth_user_id = auth.uid()
    where tax_form_id = v_live.tax_form_id returning * into v_row;
    perform wfo.fn_tax_form_log(v_row.tax_form_id, v_org, 'replaced', null);
  else
    select * into v_prev from wfo.wfo_tax_form
    where employee_id = v_emp and form_code = v_code and tax_year = v_year and status = 'withdrawn' order by version desc limit 1;
    insert into wfo.wfo_tax_form (organization_id, employee_id, form_code, tax_year, origin, status, object_path, file_name, file_size, version, supersedes_id,
                                  created_by_auth_user_id, updated_by_auth_user_id)
    values (v_org, v_emp, v_code, v_year, 'uploaded', 'prepared', v_path, v_name, nullif(v_meta->>'size', '')::bigint,
            coalesce(v_prev.version, 0) + 1, v_prev.tax_form_id, auth.uid(), auth.uid())
    returning * into v_row;
    perform wfo.fn_tax_form_log(v_row.tax_form_id, v_org, 'uploaded', null);
  end if;
  return wfo.fn_tax_form_json(v_row);
end;
$function$;
revoke all on function wfo.fn_wfo_register_tax_form_upload(jsonb) from public, anon;
grant execute on function wfo.fn_wfo_register_tax_form_upload(jsonb) to authenticated;

-- Issue selected prepared forms: all or nothing. The employee can see an issued form from then on.
create or replace function wfo.fn_wfo_issue_tax_forms(p_ids uuid[])
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_row wfo.wfo_tax_form;
  v_id uuid;
  v_i integer := 0;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_TAX_FORMS'], 'PUBLISH') then
    raise exception 'You do not have permission to issue tax forms.' using errcode = '42501';
  end if;
  perform wfo.fn_tax_form_check_ids(p_ids);
  foreach v_id in array p_ids loop
    v_i := v_i + 1;
    select * into v_row from wfo.wfo_tax_form where tax_form_id = v_id for update;
    if not found or v_row.organization_id <> v_org then
      raise exception 'Form % of %: it does not exist in your active organization. Nothing was issued.', v_i, cardinality(p_ids) using errcode = 'P0002';
    end if;
    if v_row.status <> 'prepared' then
      raise exception 'Form % of %: only a prepared employer form can be issued (this one is %). Nothing was issued.', v_i, cardinality(p_ids), v_row.status using errcode = '23514';
    end if;
    update wfo.wfo_tax_form set status = 'issued', issued_at = now(), issued_by_auth_user_id = auth.uid(), updated_at = now(), updated_by_auth_user_id = auth.uid()
    where tax_form_id = v_row.tax_form_id;
    perform wfo.fn_tax_form_log(v_row.tax_form_id, v_org, 'issued', null);
  end loop;
  return jsonb_build_object('changed', cardinality(p_ids));
end;
$function$;
revoke all on function wfo.fn_wfo_issue_tax_forms(uuid[]) from public, anon;
grant execute on function wfo.fn_wfo_issue_tax_forms(uuid[]) to authenticated;

-- Withdraw selected issued forms, with a reason: all or nothing. The row and its file stay for the history; the employee no longer sees it.
create or replace function wfo.fn_wfo_withdraw_tax_forms(p_ids uuid[], p_reason text)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_row wfo.wfo_tax_form;
  v_id uuid;
  v_i integer := 0;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_TAX_FORMS'], 'PUBLISH') then
    raise exception 'You do not have permission to withdraw tax forms.' using errcode = '42501';
  end if;
  if v_reason is null or char_length(v_reason) > 500 then
    raise exception 'Give a reason for the withdrawal (at most 500 characters).' using errcode = '23514';
  end if;
  perform wfo.fn_tax_form_check_ids(p_ids);
  foreach v_id in array p_ids loop
    v_i := v_i + 1;
    select * into v_row from wfo.wfo_tax_form where tax_form_id = v_id for update;
    if not found or v_row.organization_id <> v_org then
      raise exception 'Form % of %: it does not exist in your active organization. Nothing was withdrawn.', v_i, cardinality(p_ids) using errcode = 'P0002';
    end if;
    if v_row.status <> 'issued' then
      raise exception 'Form % of %: only an issued form can be withdrawn (this one is %). Nothing was withdrawn.', v_i, cardinality(p_ids), v_row.status using errcode = '23514';
    end if;
    update wfo.wfo_tax_form set status = 'withdrawn', withdraw_reason = v_reason, withdrawn_at = now(), withdrawn_by_auth_user_id = auth.uid(),
           updated_at = now(), updated_by_auth_user_id = auth.uid()
    where tax_form_id = v_row.tax_form_id;
    perform wfo.fn_tax_form_log(v_row.tax_form_id, v_org, 'withdrawn', v_reason);
  end loop;
  return jsonb_build_object('changed', cardinality(p_ids));
end;
$function$;
revoke all on function wfo.fn_wfo_withdraw_tax_forms(uuid[], text) from public, anon;
grant execute on function wfo.fn_wfo_withdraw_tax_forms(uuid[], text) to authenticated;

-- Approve or return selected submitted declarations: all or nothing. A return needs a reason. Nobody decides their own declaration.
create or replace function wfo.fn_wfo_decide_tax_declarations(p_ids uuid[], p_decision text, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_me uuid := wfo.fn_current_employee_id();
  v_row wfo.wfo_tax_form;
  v_id uuid;
  v_i integer := 0;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_TAX_FORMS'], 'APPROVE') then
    raise exception 'You do not have permission to approve or return declarations.' using errcode = '42501';
  end if;
  if p_decision is null or p_decision not in ('approve', 'return') then
    raise exception 'The decision must be approve or return.' using errcode = '22023';
  end if;
  if p_decision = 'return' and v_reason is null then
    raise exception 'Say why the declaration is returned, so the employee knows what to fix.' using errcode = '23514';
  end if;
  if v_reason is not null and char_length(v_reason) > 500 then
    raise exception 'The reason can be at most 500 characters.' using errcode = '23514';
  end if;
  perform wfo.fn_tax_form_check_ids(p_ids);
  foreach v_id in array p_ids loop
    v_i := v_i + 1;
    select * into v_row from wfo.wfo_tax_form where tax_form_id = v_id for update;
    if not found or v_row.organization_id <> v_org then
      raise exception 'Declaration % of %: it does not exist in your active organization. Nothing was changed.', v_i, cardinality(p_ids) using errcode = 'P0002';
    end if;
    if v_row.status <> 'submitted' then
      raise exception 'Declaration % of %: only a submitted declaration can be approved or returned (this one is %). Nothing was changed.', v_i, cardinality(p_ids), v_row.status using errcode = '23514';
    end if;
    if v_row.employee_id is not distinct from v_me then
      raise exception 'Declaration % of %: you cannot approve or return your own declaration. Nothing was changed.', v_i, cardinality(p_ids) using errcode = '42501';
    end if;
    update wfo.wfo_tax_form
    set status = case when p_decision = 'approve' then 'approved' else 'returned' end,
        return_reason = case when p_decision = 'return' then v_reason else null end,
        decided_at = now(), decided_by_auth_user_id = auth.uid(), updated_at = now(), updated_by_auth_user_id = auth.uid()
    where tax_form_id = v_row.tax_form_id;
    perform wfo.fn_tax_form_log(v_row.tax_form_id, v_org, case when p_decision = 'approve' then 'approved' else 'returned' end, v_reason);
  end loop;
  return jsonb_build_object('changed', cardinality(p_ids));
end;
$function$;
revoke all on function wfo.fn_wfo_decide_tax_declarations(uuid[], text, text) from public, anon;
grant execute on function wfo.fn_wfo_decide_tax_declarations(uuid[], text, text) to authenticated;

-- ============================================================================
-- PART 5: the employee (WFO_MY_TAX_FORMS)
-- ============================================================================

-- My tax forms: the country, who I am (PAN as last four only), my declarations in every status, and only ISSUED employer forms.
create or replace function wfo.fn_wfo_my_tax_forms()
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_me uuid := wfo.fn_current_employee_id();
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TAX_FORMS'], 'READ') then
    raise exception 'You do not have permission to view your tax forms.' using errcode = '42501';
  end if;
  if v_me is null or not exists (select 1 from wfo.wfo_employee where employee_id = v_me and organization_id = v_org) then
    raise exception 'No employee record is linked to your account in this organization.' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'country', wfo.fn_tax_form_country(v_org),
    'employee', (select jsonb_build_object('employee_id', e.employee_id, 'employee_number', e.employee_number,
                   'employee_name', btrim(coalesce(e.first_name, '') || ' ' || coalesce(e.last_name, '')), 'pan_last4', t.pan_last4)
                 from wfo.wfo_employee e left join wfo.wfo_employee_tax_profile t on t.employee_id = e.employee_id where e.employee_id = v_me),
    'forms', coalesce((
      select jsonb_agg(wfo.fn_tax_form_json(f) || jsonb_build_object('answers', f.answers) order by f.tax_year desc, f.form_code)
      from wfo.wfo_tax_form f
      where f.employee_id = v_me and f.organization_id = v_org and (f.origin = 'employee' or f.status = 'issued')), '[]'::jsonb));
end;
$function$;
revoke all on function wfo.fn_wfo_my_tax_forms() from public, anon;
grant execute on function wfo.fn_wfo_my_tax_forms() to authenticated;

-- Save my declaration's answers. No live row: a draft is created. Draft or returned: answers replaced. Approved: reopened as a draft, next version
-- (payroll approves again). Submitted: refused until payroll decides.
create or replace function wfo.fn_wfo_save_my_tax_declaration(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_me uuid := wfo.fn_current_employee_id();
  v_code text;
  v_year text;
  v_answers jsonb;
  v_row wfo.wfo_tax_form;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TAX_FORMS'], 'UPDATE') then
    raise exception 'You do not have permission to change your declaration.' using errcode = '42501';
  end if;
  if v_me is null or not exists (select 1 from wfo.wfo_employee where employee_id = v_me and organization_id = v_org) then
    raise exception 'No employee record is linked to your account in this organization.' using errcode = '42501';
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'The declaration is missing.' using errcode = '22023';
  end if;
  v_code := p_payload->>'formCode';
  v_year := p_payload->>'taxYear';
  v_answers := p_payload->'answers';
  perform wfo.fn_tax_form_check_code_year(v_org, v_code, v_year);
  if v_code not in ('IN_FORM12BB', 'US_W4') then
    raise exception 'Only Form 12BB or W-4 is filled in by the employee.' using errcode = '23514';
  end if;
  if v_answers is null or jsonb_typeof(v_answers) <> 'object' or octet_length(v_answers::text) > 20000 then
    raise exception 'The answers must be a set of fields, at most 20,000 characters in all.' using errcode = '22023';
  end if;

  select * into v_row from wfo.wfo_tax_form where employee_id = v_me and form_code = v_code and tax_year = v_year and status <> 'withdrawn' for update;
  if not found then
    insert into wfo.wfo_tax_form (organization_id, employee_id, form_code, tax_year, origin, status, answers, created_by_auth_user_id, updated_by_auth_user_id)
    values (v_org, v_me, v_code, v_year, 'employee', 'draft', v_answers, auth.uid(), auth.uid()) returning * into v_row;
    perform wfo.fn_tax_form_log(v_row.tax_form_id, v_org, 'saved', null);
  elsif v_row.status = 'submitted' then
    raise exception 'This declaration is with payroll. You can change it after they approve or return it.' using errcode = '23514';
  elsif v_row.status = 'approved' then
    update wfo.wfo_tax_form set status = 'draft', answers = v_answers, version = version + 1, decided_at = null, decided_by_auth_user_id = null,
           updated_at = now(), updated_by_auth_user_id = auth.uid()
    where tax_form_id = v_row.tax_form_id returning * into v_row;
    perform wfo.fn_tax_form_log(v_row.tax_form_id, v_org, 'reopened', null);
  else
    update wfo.wfo_tax_form set answers = v_answers, updated_at = now(), updated_by_auth_user_id = auth.uid()
    where tax_form_id = v_row.tax_form_id returning * into v_row;
    perform wfo.fn_tax_form_log(v_row.tax_form_id, v_org, 'saved', null);
  end if;
  return wfo.fn_tax_form_json(v_row) || jsonb_build_object('answers', v_row.answers);
end;
$function$;
revoke all on function wfo.fn_wfo_save_my_tax_declaration(jsonb) from public, anon;
grant execute on function wfo.fn_wfo_save_my_tax_declaration(jsonb) to authenticated;

-- Send my draft or returned declaration to payroll.
create or replace function wfo.fn_wfo_submit_my_tax_declaration(p_tax_form_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_me uuid := wfo.fn_current_employee_id();
  v_row wfo.wfo_tax_form;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TAX_FORMS'], 'UPDATE') then
    raise exception 'You do not have permission to submit your declaration.' using errcode = '42501';
  end if;
  select * into v_row from wfo.wfo_tax_form where tax_form_id = p_tax_form_id for update;
  if not found or v_row.organization_id <> v_org or v_row.employee_id is distinct from v_me or v_row.origin <> 'employee' then
    raise exception 'That declaration is not yours.' using errcode = '42501';
  end if;
  if v_row.status not in ('draft', 'returned') then
    raise exception 'Only a draft or returned declaration can be submitted (this one is %).', v_row.status using errcode = '23514';
  end if;
  if v_row.answers is null or v_row.answers = '{}'::jsonb then
    raise exception 'Fill in the declaration before submitting it.' using errcode = '23514';
  end if;
  update wfo.wfo_tax_form set status = 'submitted', return_reason = null, submitted_at = now(), submitted_by_auth_user_id = auth.uid(),
         updated_at = now(), updated_by_auth_user_id = auth.uid()
  where tax_form_id = p_tax_form_id returning * into v_row;
  perform wfo.fn_tax_form_log(v_row.tax_form_id, v_org, 'submitted', null);
  return wfo.fn_tax_form_json(v_row) || jsonb_build_object('answers', v_row.answers);
end;
$function$;
revoke all on function wfo.fn_wfo_submit_my_tax_declaration(uuid) from public, anon;
grant execute on function wfo.fn_wfo_submit_my_tax_declaration(uuid) to authenticated;

-- Record a proof the browser has already stored at <org>/<my employee id>/proofs/<file>, against my draft or returned declaration.
create or replace function wfo.fn_wfo_register_tax_form_proof(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_me uuid := wfo.fn_current_employee_id();
  v_form wfo.wfo_tax_form;
  v_id uuid;
  v_path text := nullif(p_payload->>'objectPath', '');
  v_name text := nullif(btrim(coalesce(p_payload->>'fileName', '')), '');
  v_section text := p_payload->>'section';
  v_parts text[];
  v_meta jsonb;
  v_att wfo.wfo_tax_form_attachment;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TAX_FORMS'], 'UPDATE') then
    raise exception 'You do not have permission to add proofs.' using errcode = '42501';
  end if;
  begin
    v_id := nullif(p_payload->>'taxFormId', '')::uuid;
  exception when invalid_text_representation then
    raise exception 'The declaration id is not valid.' using errcode = '22023';
  end;
  select * into v_form from wfo.wfo_tax_form where tax_form_id = v_id for update;
  if not found or v_form.organization_id <> v_org or v_form.employee_id is distinct from v_me or v_form.origin <> 'employee' then
    raise exception 'That declaration is not yours.' using errcode = '42501';
  end if;
  if v_form.status not in ('draft', 'returned') then
    raise exception 'Proofs can be added only while the declaration is a draft or returned.' using errcode = '23514';
  end if;
  if v_section is null or v_section !~ '^[a-z0-9_]{1,40}$' then
    raise exception 'Say which part of the declaration the proof is for.' using errcode = '22023';
  end if;
  if v_name is null or char_length(v_name) > 200 then
    raise exception 'The file needs a name of at most 200 characters.' using errcode = '22023';
  end if;
  if (select count(*) from wfo.wfo_tax_form_attachment where tax_form_id = v_id) >= 30 then
    raise exception 'A declaration can hold at most 30 proofs.' using errcode = '23514';
  end if;
  v_parts := storage.foldername(coalesce(v_path, ''));
  if v_path is null or coalesce(array_length(v_parts, 1), 0) <> 3 or v_parts[1] <> v_org::text or v_parts[2] <> v_me::text or v_parts[3] <> 'proofs' then
    raise exception 'The stored file is not in your proofs folder.' using errcode = '23514';
  end if;
  select o.metadata into v_meta from storage.objects o where o.bucket_id = 'wfo-tax-forms' and o.name = v_path;
  if not found then
    raise exception 'The file was not found in storage. Upload it again.' using errcode = 'P0002';
  end if;
  if exists (select 1 from wfo.wfo_tax_form_attachment where object_path = v_path) then
    raise exception 'That stored file is already recorded.' using errcode = '23505';
  end if;
  insert into wfo.wfo_tax_form_attachment (organization_id, tax_form_id, section, object_path, file_name, file_size, created_by_auth_user_id)
  values (v_org, v_id, v_section, v_path, v_name, nullif(v_meta->>'size', '')::bigint, auth.uid()) returning * into v_att;
  perform wfo.fn_tax_form_log(v_id, v_org, 'proof_added', v_name);
  return jsonb_build_object('attachment_id', v_att.attachment_id, 'section', v_att.section, 'file_name', v_att.file_name, 'file_size', v_att.file_size, 'created_at', v_att.created_at);
end;
$function$;
revoke all on function wfo.fn_wfo_register_tax_form_proof(jsonb) from public, anon;
grant execute on function wfo.fn_wfo_register_tax_form_proof(jsonb) to authenticated;

-- Remove a proof from my draft or returned declaration. The stored object stays (no DELETE policy) but can no longer be read.
create or replace function wfo.fn_wfo_remove_tax_form_proof(p_attachment_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_me uuid := wfo.fn_current_employee_id();
  v_att wfo.wfo_tax_form_attachment;
  v_form wfo.wfo_tax_form;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TAX_FORMS'], 'UPDATE') then
    raise exception 'You do not have permission to remove proofs.' using errcode = '42501';
  end if;
  select * into v_att from wfo.wfo_tax_form_attachment where attachment_id = p_attachment_id;
  if found then
    select * into v_form from wfo.wfo_tax_form where tax_form_id = v_att.tax_form_id for update;
  end if;
  if v_att.attachment_id is null or v_form.organization_id <> v_org or v_form.employee_id is distinct from v_me then
    raise exception 'That proof is not yours.' using errcode = '42501';
  end if;
  if v_form.status not in ('draft', 'returned') then
    raise exception 'Proofs can be removed only while the declaration is a draft or returned.' using errcode = '23514';
  end if;
  delete from wfo.wfo_tax_form_attachment where attachment_id = p_attachment_id;
  perform wfo.fn_tax_form_log(v_form.tax_form_id, v_org, 'proof_removed', v_att.file_name);
  return jsonb_build_object('removed', 1);
end;
$function$;
revoke all on function wfo.fn_wfo_remove_tax_form_proof(uuid) from public, anon;
grant execute on function wfo.fn_wfo_remove_tax_form_proof(uuid) to authenticated;

-- ============================================================================
-- PART 6: both sides
-- ============================================================================

-- One form with its answers, proofs and history. Payroll with READ on MFIN_TAX_FORMS (not a declaration never submitted);
-- or its own employee with READ on WFO_MY_TAX_FORMS (a declaration in any status, an employer form only while issued).
create or replace function wfo.fn_wfo_tax_form_detail(p_tax_form_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_row wfo.wfo_tax_form;
  v_payroll boolean;
  v_own boolean;
begin
  select * into v_row from wfo.wfo_tax_form where tax_form_id = p_tax_form_id;
  if not found or v_row.organization_id <> v_org then
    raise exception 'That form does not exist in your active organization.' using errcode = 'P0002';
  end if;
  v_payroll := admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_TAX_FORMS'], 'READ')
               and not (v_row.origin = 'employee' and v_row.status = 'draft' and v_row.submitted_at is null);
  v_own := v_row.employee_id is not distinct from wfo.fn_current_employee_id()
           and (v_row.origin = 'employee' or v_row.status = 'issued')
           and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TAX_FORMS'], 'READ');
  if not (v_payroll or v_own) then
    raise exception 'You do not have permission to view this form.' using errcode = '42501';
  end if;
  return wfo.fn_tax_form_json(v_row) || jsonb_build_object(
    'answers', v_row.answers,
    'employee', (select jsonb_build_object('employee_id', e.employee_id, 'employee_number', e.employee_number,
                   'employee_name', btrim(coalesce(e.first_name, '') || ' ' || coalesce(e.last_name, '')), 'pan_last4', t.pan_last4)
                 from wfo.wfo_employee e left join wfo.wfo_employee_tax_profile t on t.employee_id = e.employee_id where e.employee_id = v_row.employee_id),
    'proofs', coalesce((select jsonb_agg(jsonb_build_object('attachment_id', a.attachment_id, 'section', a.section, 'file_name', a.file_name,
                                 'file_size', a.file_size, 'created_at', a.created_at) order by a.created_at)
                        from wfo.wfo_tax_form_attachment a where a.tax_form_id = v_row.tax_form_id), '[]'::jsonb),
    'history', case when v_payroll then coalesce((
                 select jsonb_agg(jsonb_build_object('action', ev.action, 'reason', ev.reason, 'at', ev.created_at, 'actor_auth_user_id', ev.actor_auth_user_id) order by ev.created_at desc)
                 from wfo.wfo_tax_form_event ev where ev.tax_form_id = v_row.tax_form_id), '[]'::jsonb)
               else coalesce((
                 select jsonb_agg(jsonb_build_object('action', ev.action, 'reason', ev.reason, 'at', ev.created_at) order by ev.created_at desc)
                 from wfo.wfo_tax_form_event ev where ev.tax_form_id = v_row.tax_form_id), '[]'::jsonb) end);
end;
$function$;
revoke all on function wfo.fn_wfo_tax_form_detail(uuid) from public, anon;
grant execute on function wfo.fn_wfo_tax_form_detail(uuid) to authenticated;

-- Open a file: checks the same rules as the bucket policy, writes the download log, and returns the object path for a short signed link.
-- p_kind 'form' (p_id = tax_form_id) or 'proof' (p_id = attachment_id).
create or replace function wfo.fn_wfo_tax_form_file(p_kind text, p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_org bigint := wfo.fn_tax_form_session();
  v_form wfo.wfo_tax_form;
  v_att wfo.wfo_tax_form_attachment;
  v_path text;
  v_name text;
  v_access text;
begin
  if p_kind = 'form' then
    select * into v_form from wfo.wfo_tax_form where tax_form_id = p_id;
    v_path := v_form.object_path; v_name := v_form.file_name;
  elsif p_kind = 'proof' then
    select * into v_att from wfo.wfo_tax_form_attachment where attachment_id = p_id;
    select * into v_form from wfo.wfo_tax_form where tax_form_id = v_att.tax_form_id;
    v_path := v_att.object_path; v_name := v_att.file_name;
  else
    raise exception 'Say whether a form or a proof is opened.' using errcode = '22023';
  end if;
  if v_form.tax_form_id is null or v_form.organization_id <> v_org or v_path is null then
    raise exception 'That file does not exist in your active organization.' using errcode = 'P0002';
  end if;
  if admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_TAX_FORMS'], 'DOWNLOAD')
     and not (v_form.origin = 'employee' and v_form.status = 'draft' and v_form.submitted_at is null) then
    v_access := 'payroll';
  elsif v_form.employee_id is not distinct from wfo.fn_current_employee_id()
        and (p_kind = 'proof' or v_form.status = 'issued')
        and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TAX_FORMS'], 'DOWNLOAD') then
    v_access := 'employee';
  else
    raise exception 'You do not have permission to open this file.' using errcode = '42501';
  end if;
  insert into wfo.wfo_tax_form_download_log (organization_id, tax_form_id, attachment_id, access, actor_auth_user_id)
  values (v_org, v_form.tax_form_id, v_att.attachment_id, v_access, auth.uid());
  return jsonb_build_object('object_path', v_path, 'file_name', v_name, 'bucket', 'wfo-tax-forms');
end;
$function$;
revoke all on function wfo.fn_wfo_tax_form_file(text, uuid) from public, anon;
grant execute on function wfo.fn_wfo_tax_form_file(text, uuid) to authenticated;

-- ============================================================================
-- POSTCHECK
-- ============================================================================
do $postcheck$
declare
  v_fn text;
begin
  foreach v_fn in array array[
    'wfo.fn_wfo_tax_forms(text)', 'wfo.fn_wfo_register_tax_form_upload(jsonb)', 'wfo.fn_wfo_issue_tax_forms(uuid[])', 'wfo.fn_wfo_withdraw_tax_forms(uuid[],text)',
    'wfo.fn_wfo_decide_tax_declarations(uuid[],text,text)', 'wfo.fn_wfo_my_tax_forms()', 'wfo.fn_wfo_save_my_tax_declaration(jsonb)', 'wfo.fn_wfo_submit_my_tax_declaration(uuid)',
    'wfo.fn_wfo_register_tax_form_proof(jsonb)', 'wfo.fn_wfo_remove_tax_form_proof(uuid)', 'wfo.fn_wfo_tax_form_detail(uuid)', 'wfo.fn_wfo_tax_form_file(text,uuid)',
    'wfo.fn_tax_form_object_writable(text)', 'wfo.fn_tax_form_object_readable(text)'] loop
    if not has_function_privilege('authenticated', v_fn, 'EXECUTE') or has_function_privilege('anon', v_fn, 'EXECUTE') then
      raise exception 'TAX_FORMS_STORE_DRIFT: postcheck failed, % is not authenticated-only. Rolling back.', v_fn;
    end if;
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_fn)) then
      raise exception 'TAX_FORMS_STORE_DRIFT: postcheck failed, % is not SECURITY DEFINER. Rolling back.', v_fn;
    end if;
  end loop;
  foreach v_fn in array array['wfo.fn_tax_form_session()', 'wfo.fn_tax_form_country(bigint)', 'wfo.fn_tax_form_check_code_year(bigint,text,text)',
                              'wfo.fn_tax_form_log(uuid,bigint,text,text)', 'wfo.fn_tax_form_check_ids(uuid[])', 'wfo.fn_tax_form_json(wfo.wfo_tax_form)'] loop
    if has_function_privilege('authenticated', v_fn, 'EXECUTE') or has_function_privilege('anon', v_fn, 'EXECUTE') then
      raise exception 'TAX_FORMS_STORE_DRIFT: postcheck failed, internal % is callable by a client role. Rolling back.', v_fn;
    end if;
  end loop;
  if has_table_privilege('authenticated', 'wfo.wfo_tax_form', 'SELECT') or has_table_privilege('anon', 'wfo.wfo_tax_form', 'SELECT') then
    raise exception 'TAX_FORMS_STORE_DRIFT: postcheck failed, a client role can read wfo_tax_form directly. Rolling back.';
  end if;
  if not exists (select 1 from storage.buckets where id = 'wfo-tax-forms' and public = false) then
    raise exception 'TAX_FORMS_STORE_DRIFT: postcheck failed, bucket wfo-tax-forms is missing or public. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261111093000', 'tax_forms_store');

commit;
