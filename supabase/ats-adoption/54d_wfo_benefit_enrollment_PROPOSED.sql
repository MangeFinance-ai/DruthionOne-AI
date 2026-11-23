-- PROPOSED -- NOT APPLIED. Payroll program, addendum item 6: benefit enrollments (a dated, insert-only table and two functions).
-- Records itself in supabase_migrations.schema_migrations as 20261112233000 (name wfo_benefit_enrollment). Apply AFTER file 54a (20261112232000). No data is read or changed.
--
-- WHAT IT ADDS
--   wfo.wfo_benefit_enrollment   one row per enrollment version: plan_name, benefit_type, coverage, employee_amount, employer_amount, currency_code, how_paid, effective_from, effective_to, notes,
--                                replaces_enrollment_id. INSERT-ONLY: a trigger refuses UPDATE and DELETE (23514). An edit is a NEW row that names the row it replaces; ending a plan is a new row with an end date.
--                                The "current" rows of a person are the rows no other row replaces. RLS is on and no grant is given: the table is reached only through the two functions.
--   wfo.fn_benefit_enrollments_list(p_employee_id uuid, p_include_history boolean default false) returns jsonb
--                                READ on WFO_HR_EMP_BENEFITS (an HR user) or the person themself with READ on WFO_MY_BENEFITS. Returns {employee_id, rows:[...]}; an empty list is {rows: []}.
--   wfo.fn_benefit_enrollment_save(p_employee_id uuid, p_replaces uuid, p_payload jsonb) returns jsonb
--                                CREATE (no p_replaces) or UPDATE (with p_replaces) on WFO_HR_EMP_BENEFITS. Refuses your own record (the same rule as bank and tax), another organization, a row already replaced.
-- NOT DONE ON PURPOSE: no link to payslips or to pay; no pay deduction is created from an enrollment. The currency is never defaulted (a missing one is refused).
-- The interface WFO_HR_EMP_BENEFITS and its grants come with files 56 and 56g (apply those last). Until then both functions answer 42501 to everyone, which is the safe state.
-- Errors: 28000, 42501, 23514, P0002.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112233000') then
    raise exception 'BEN_DRIFT: ledger row 20261112233000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112232000') then
    raise exception 'BEN_DRIFT: file 54a (ledger 20261112232000) is not applied; apply it first. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_benefit_enrollment') is not null then
    raise exception 'BEN_DRIFT: wfo.wfo_benefit_enrollment already exists. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_wfo_is_own_employee(uuid)') is null then
    raise exception 'BEN_DRIFT: wfo.fn_wfo_is_own_employee(uuid) is missing. Nothing was changed.';
  end if;
end $preflight$;

create table wfo.wfo_benefit_enrollment (
  enrollment_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  employee_id uuid not null,
  plan_name text not null check (char_length(btrim(plan_name)) between 1 and 120),
  benefit_type text not null check (benefit_type in ('health', 'dental', 'vision', 'retirement', 'life', 'disability', 'other')),
  coverage text check (coverage is null or char_length(coverage) <= 120),
  employee_amount numeric(14, 2) not null default 0 check (employee_amount >= 0),
  employer_amount numeric(14, 2) not null default 0 check (employer_amount >= 0),
  currency_code char(3) not null check (currency_code ~ '^[A-Z]{3}$'),
  how_paid text not null check (how_paid in ('payroll_deduction', 'employer_paid', 'paid_directly', 'other')),
  effective_from date not null,
  effective_to date,
  notes text check (notes is null or char_length(notes) <= 500),
  replaces_enrollment_id uuid references wfo.wfo_benefit_enrollment (enrollment_id),
  created_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  constraint wfo_benefit_enrollment_period_chk check (effective_to is null or effective_to >= effective_from)
);
create unique index ux_wfo_benefit_enrollment_replaced on wfo.wfo_benefit_enrollment (replaces_enrollment_id) where replaces_enrollment_id is not null;
create index ix_wfo_benefit_enrollment_employee on wfo.wfo_benefit_enrollment (employee_id, effective_from);
alter table wfo.wfo_benefit_enrollment enable row level security;
revoke all on table wfo.wfo_benefit_enrollment from public, anon, authenticated;

create function wfo.fn_wfo_benefit_enrollment_immutable()
returns trigger language plpgsql security definer set search_path = wfo, pg_temp as $fn$
begin
  raise exception 'Benefit enrollment history cannot be changed. Add a new version instead.' using errcode = '23514';
end;
$fn$;
revoke all on function wfo.fn_wfo_benefit_enrollment_immutable() from public, anon, authenticated;
create trigger trg_wfo_benefit_enrollment_immutable before update or delete on wfo.wfo_benefit_enrollment
  for each row execute function wfo.fn_wfo_benefit_enrollment_immutable();

create function wfo.fn_benefit_enrollments_list(p_employee_id uuid, p_include_history boolean default false)
returns jsonb language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare v_org bigint; v_rows jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if admin.fn_caller_organization_id() is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  select e.organization_id into v_org from wfo.wfo_employee e where e.employee_id = p_employee_id;
  if not found or v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not (admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_BENEFITS'], 'READ')
          or (wfo.fn_wfo_is_own_employee(p_employee_id) and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_BENEFITS'], 'READ'))) then
    raise exception 'You do not have READ permission on Benefit enrollments.' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'enrollment_id', b.enrollment_id, 'plan_name', b.plan_name, 'benefit_type', b.benefit_type, 'coverage', b.coverage,
           'employee_amount', b.employee_amount, 'employer_amount', b.employer_amount, 'currency_code', b.currency_code, 'how_paid', b.how_paid,
           'effective_from', b.effective_from, 'effective_to', b.effective_to, 'notes', b.notes, 'replaces_enrollment_id', b.replaces_enrollment_id,
           'is_current', not exists (select 1 from wfo.wfo_benefit_enrollment n where n.replaces_enrollment_id = b.enrollment_id),
           'is_active', b.effective_from <= current_date and (b.effective_to is null or b.effective_to >= current_date),
           'created_at', b.created_at) order by b.effective_from desc, b.created_at desc), '[]'::jsonb)
    into v_rows
    from wfo.wfo_benefit_enrollment b
   where b.employee_id = p_employee_id and b.organization_id = v_org
     and (p_include_history or not exists (select 1 from wfo.wfo_benefit_enrollment n where n.replaces_enrollment_id = b.enrollment_id));
  return jsonb_build_object('employee_id', p_employee_id, 'rows', v_rows);
end
$f$;

create function wfo.fn_benefit_enrollment_save(p_employee_id uuid, p_replaces uuid, p_payload jsonb)
returns jsonb language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org bigint; v_login uuid; v_old wfo.wfo_benefit_enrollment; v_row wfo.wfo_benefit_enrollment;
  v_plan text; v_type text; v_cov text; v_ee numeric; v_er numeric; v_ccy text; v_paid text; v_from date; v_to date; v_notes text;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if admin.fn_caller_organization_id() is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  select e.organization_id, e.auth_user_id into v_org, v_login from wfo.wfo_employee e where e.employee_id = p_employee_id;
  if not found or v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if v_login is not null and v_login = auth.uid() then
    raise exception 'You cannot change your own benefit enrollments. Ask another HR admin or organization admin.' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('benefit_enrollment:' || p_employee_id::text, 0));
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_BENEFITS'], case when p_replaces is null then 'CREATE' else 'UPDATE' end) then
    raise exception 'You do not have % permission on Benefit enrollments.', case when p_replaces is null then 'CREATE' else 'UPDATE' end using errcode = '42501';
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'Enrollment details are required.' using errcode = '23514';
  end if;
  if p_replaces is not null then
    select * into v_old from wfo.wfo_benefit_enrollment b where b.enrollment_id = p_replaces and b.employee_id = p_employee_id and b.organization_id = v_org;
    if not found then raise exception 'That enrollment was not found.' using errcode = 'P0002'; end if;
    if exists (select 1 from wfo.wfo_benefit_enrollment n where n.replaces_enrollment_id = p_replaces) then
      raise exception 'That enrollment was already changed. Reload and try again.' using errcode = '23514';
    end if;
  end if;
  v_plan  := nullif(btrim(p_payload ->> 'plan_name'), '');
  v_type  := lower(btrim(coalesce(p_payload ->> 'benefit_type', '')));
  v_cov   := nullif(btrim(p_payload ->> 'coverage'), '');
  v_ccy   := upper(btrim(coalesce(p_payload ->> 'currency_code', '')));
  v_paid  := lower(btrim(coalesce(p_payload ->> 'how_paid', '')));
  v_notes := nullif(btrim(p_payload ->> 'notes'), '');
  begin
    v_ee   := coalesce(nullif(p_payload ->> 'employee_amount', '')::numeric, 0);
    v_er   := coalesce(nullif(p_payload ->> 'employer_amount', '')::numeric, 0);
    v_from := nullif(p_payload ->> 'effective_from', '')::date;
    v_to   := nullif(p_payload ->> 'effective_to', '')::date;
  exception when others then
    raise exception 'Amounts must be numbers and dates must be valid dates.' using errcode = '23514';
  end;
  if v_plan is null then raise exception 'Enter the plan name.' using errcode = '23514'; end if;
  if v_type not in ('health', 'dental', 'vision', 'retirement', 'life', 'disability', 'other') then raise exception 'Choose the benefit type.' using errcode = '23514'; end if;
  if v_ccy !~ '^[A-Z]{3}$' then raise exception 'Choose the currency of the amounts.' using errcode = '23514'; end if;
  if v_paid not in ('payroll_deduction', 'employer_paid', 'paid_directly', 'other') then raise exception 'Choose how the employee amount is paid.' using errcode = '23514'; end if;
  if v_from is null then raise exception 'Enter the date the enrollment starts.' using errcode = '23514'; end if;
  if v_ee < 0 or v_er < 0 then raise exception 'Amounts cannot be negative.' using errcode = '23514'; end if;
  if v_to is not null and v_to < v_from then raise exception 'The end date cannot be before the start date.' using errcode = '23514'; end if;
  insert into wfo.wfo_benefit_enrollment (organization_id, employee_id, plan_name, benefit_type, coverage, employee_amount, employer_amount, currency_code, how_paid,
                                          effective_from, effective_to, notes, replaces_enrollment_id, created_by_auth_user_id)
  values (v_org, p_employee_id, v_plan, v_type, v_cov, v_ee, v_er, v_ccy, v_paid, v_from, v_to, v_notes, p_replaces, auth.uid())
  returning * into v_row;
  return jsonb_build_object('enrollment_id', v_row.enrollment_id, 'employee_id', v_row.employee_id, 'plan_name', v_row.plan_name, 'replaces_enrollment_id', v_row.replaces_enrollment_id,
    'effective_from', v_row.effective_from, 'effective_to', v_row.effective_to);
end
$f$;

revoke all on function wfo.fn_benefit_enrollments_list(uuid, boolean) from public, anon;
revoke all on function wfo.fn_benefit_enrollment_save(uuid, uuid, jsonb) from public, anon;
grant execute on function wfo.fn_benefit_enrollments_list(uuid, boolean) to authenticated, service_role;
grant execute on function wfo.fn_benefit_enrollment_save(uuid, uuid, jsonb) to authenticated, service_role;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_benefit_enrollments_list(uuid,boolean)', 'execute') or has_function_privilege('anon', 'wfo.fn_benefit_enrollment_save(uuid,uuid,jsonb)', 'execute') then
    raise exception 'BEN_POSTCHECK: anon can execute an enrollment function. Rolling back.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_benefit_enrollment', 'select') then
    raise exception 'BEN_POSTCHECK: authenticated can read the enrollment table directly. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112233000', 'wfo_benefit_enrollment');

commit;
