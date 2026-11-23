-- Druthion ATS Company Master (schema `ats`). Follows 100. PROPOSED: NOT applied to any project. Apply only with the owner's separate approval, never with `supabase db push`.
--
-- WHAT IT IS. ats.company: the organization's external business relationships -- clients, staffing vendors, partners (company_type CLIENT | VENDOR | BOTH).
--   NOT an Admin Hub tenant organization (admin.organization) and NOT a finance record. One company can be a vendor today and a direct client later: change
--   company_type to BOTH, no second record.
--
-- HOW IT REUSES THE EXISTING DATA (no ids change, nothing in MFIN is touched):
--   * Five ATS tables carry a `vendor_id` that pointed at mfin.vendor(id): job_opening, vendor_contact, submission, vendor_requisition_quota, vendor_metric_point.
--     The column keeps its NAME (renaming would break every command and screen); it now means "the company id". Each vendor that ATS rows ALREADY reference is
--     given a company row with THE SAME UUID (company.mfin_vendor_id = that id: the explicit, one-to-one mapping), so every existing row keeps its value and no data is rewritten.
--     Finance vendors that no ATS row references are NOT copied. The five foreign keys are re-pointed from mfin.vendor(id) to ats.company(organization_id, id).
--   * job_opening gets client_company_id (the END CLIENT). client_name stays (the list screens and the 98 duplicate check read it) and becomes nullable so a DRAFT can be
--     saved with no company; a non-draft needs a client_name or a client_company_id. A trigger copies the company's name into client_name when client_company_id is set.
--     The trigger also keeps roles honest: the end client must be CLIENT or BOTH, the vendor VENDOR or BOTH, both ACTIVE (checked when the value is set or changed).
--
-- FUNCTIONS CHANGED (asserted text edits of the live bodies; each needle must occur the exact number of times, else nothing changes):
--   fn_prepare_submission (73), fn_record_vendor_metric (79), fn_check_submission_duplicates (98): "vendor exists in mfin.vendor" -> "company exists, is ACTIVE, in this organization".
--   fn_list_vendors (90) is left as it is and is no longer used by the screens.
-- NEW: ats.fn_set_primary_contact(contact, expected_revision): the only way to move the primary flag (at most ONE ACTIVE primary per company, enforced by the existing partial unique index).
--
-- SECURITY. RLS forced; the two restrictive guards (active organization, must-change-password) like every ats table. Read: ATS_VENDOR / ATS_SUBMISSION / ATS_OPENING / ATS_INTERVIEW /
--   ATS_DASHBOARD / ATS_REPORT / ATS_PIPELINE READ. Insert: ATS_VENDOR or ATS_OPENING CREATE (a recruiter adds a company from the requirement form). Update: ATS_VENDOR UPDATE.
--   Column grants: organization_id only at insert; mfin_vendor_id is NEVER writable by a client (a tenant could otherwise map another tenant's finance vendor). No DELETE: archive with status INACTIVE.
begin;

create function pg_temp.ats101_patch(p_sig text, p_old text, p_new text, p_times integer default 1) returns void language plpgsql as $$
declare v_def text; v_n integer;
begin
  v_def := pg_get_functiondef(p_sig::regprocedure);
  v_n := (length(v_def) - length(replace(v_def, p_old, ''))) / length(p_old);
  if v_n <> p_times then
    raise exception 'ATS101_PRECONDITION: % has % occurrence(s) of the text to change, expected %. Nothing was changed.', p_sig, v_n, p_times using errcode = '55000';
  end if;
  execute replace(v_def, p_old, p_new);
end $$;

do $pre$
begin
  if to_regclass('ats.job_opening') is null or to_regclass('ats.vendor_contact') is null or to_regclass('ats.submission') is null
     or to_regclass('ats.vendor_requisition_quota') is null or to_regclass('ats.vendor_metric_point') is null or to_regclass('mfin.vendor') is null then
    raise exception 'ATS101_PRECONDITION: an ats table or mfin.vendor is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regclass('ats.company') is not null then
    raise exception 'ATS101_PRECONDITION: ats.company already exists (101 is already applied). Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_guard_79(text[],text)') is null or to_regprocedure('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)') is null
     or to_regprocedure('ats.fn_record_vendor_metric(uuid,text,date,date,numeric,text)') is null or to_regprocedure('ats.fn_check_submission_duplicates(uuid,uuid)') is null then
    raise exception 'ATS101_PRECONDITION: fn_guard_79, fn_prepare_submission, fn_record_vendor_metric or fn_check_submission_duplicates is missing (apply 73-98 first). Nothing was changed.' using errcode = '55000';
  end if;
end $pre$;

-- 1 the table ----------------------------------------------------------------------------------------------
create table ats.company (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  name text not null check (btrim(name) <> '' and char_length(name) <= 200),
  name_key text generated always as (lower(regexp_replace(btrim(name), '\s+', ' ', 'g'))) stored,
  company_type text not null default 'CLIENT' check (company_type in ('CLIENT','VENDOR','BOTH')),
  industry text check (char_length(industry) <= 120),
  website text check (char_length(website) <= 300 and website ~* '^https?://[^\s]+$'),
  email text check (char_length(email) <= 254 and email ~ '^[^@\s]+@[^@\s]+$'),
  phone text check (char_length(phone) <= 40 and phone ~ '^[0-9+(). x-]+$'),
  address_line text check (char_length(address_line) <= 300),
  city text check (char_length(city) <= 120),
  state text check (char_length(state) <= 120),
  country text check (char_length(country) <= 120),
  status text not null default 'ACTIVE' check (status in ('ACTIVE','INACTIVE')),
  notes text check (char_length(notes) <= 4000),
  mfin_vendor_id uuid,   -- mapping only, deliberately NO foreign key: ATS must never restrict what finance can delete
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  unique (organization_id, id)
);
create unique index company_name_uidx on ats.company (organization_id, name_key);
create unique index company_mfin_vendor_uidx on ats.company (organization_id, mfin_vendor_id) where mfin_vendor_id is not null;
create index company_org_status_idx on ats.company (organization_id, status, company_type);
create trigger company_touch before insert or update on ats.company for each row execute function ats.tg_touch_row();

alter table ats.company enable row level security;
alter table ats.company force row level security;
revoke all on ats.company from public, anon, authenticated;
grant all on ats.company to service_role;
grant select on ats.company to authenticated;
grant insert (organization_id, name, company_type, industry, website, email, phone, address_line, city, state, country, status, notes) on ats.company to authenticated;
grant update (name, company_type, industry, website, email, phone, address_line, city, state, country, status, notes) on ats.company to authenticated;
create policy active_organization_only on ats.company as restrictive for all to authenticated
  using (organization_id = (select admin.fn_caller_organization_id())) with check (organization_id = (select admin.fn_caller_organization_id()));
create policy must_change_password_guard on ats.company as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy company_read on ats.company for select to authenticated
  using ((select ats.fn_can(array['ATS_VENDOR','ATS_SUBMISSION','ATS_OPENING','ATS_INTERVIEW','ATS_DASHBOARD','ATS_REPORT','ATS_PIPELINE'], 'READ')));
create policy company_create on ats.company for insert to authenticated
  with check ((select ats.fn_can(array['ATS_VENDOR','ATS_OPENING'], 'CREATE')));
create policy company_update on ats.company for update to authenticated
  using ((select ats.fn_can(array['ATS_VENDOR'], 'UPDATE'))) with check ((select ats.fn_can(array['ATS_VENDOR'], 'UPDATE')));

-- 2 a company that is still used in a role cannot lose that role ---------------------------------------------
create function ats.tg_company_role_guard() returns trigger language plpgsql security definer set search_path = ats, pg_temp as $$
begin
  if new.company_type = 'VENDOR' and exists (select 1 from ats.job_opening o where o.organization_id = old.organization_id and o.client_company_id = old.id) then
    raise exception 'This company is the end client of a requirement, so it must stay a Client (or Both).' using errcode = '55000';
  end if;
  if new.company_type = 'CLIENT' and exists (select 1 from ats.job_opening o where o.organization_id = old.organization_id and o.vendor_id = old.id) then
    raise exception 'This company is the vendor of a requirement, so it must stay a Vendor (or Both).' using errcode = '55000';
  end if;
  return new;
end $$;
revoke all on function ats.tg_company_role_guard() from public, anon, authenticated;

-- 3 backfill: every finance vendor an ATS row already references becomes a company with the SAME id -------------
insert into ats.company (id, organization_id, name, company_type, status, mfin_vendor_id)
select v.id, v.organization_id,
       case when row_number() over (partition by v.organization_id, lower(regexp_replace(btrim(coalesce(v.vendor_name, '')), '\s+', ' ', 'g')) order by v.id) = 1
            then coalesce(nullif(btrim(v.vendor_name), ''), 'Vendor ' || left(v.id::text, 8))
            else coalesce(nullif(btrim(v.vendor_name), ''), 'Vendor') || ' (' || left(v.id::text, 8) || ')' end,
       'VENDOR', 'ACTIVE', v.id
  from mfin.vendor v
 where v.id in (select vendor_id from ats.job_opening where vendor_id is not null
                union select vendor_id from ats.vendor_contact union select vendor_id from ats.submission where vendor_id is not null
                union select vendor_id from ats.vendor_requisition_quota union select vendor_id from ats.vendor_metric_point);

-- 4 re-point the five foreign keys (mfin.vendor(id) -> ats.company(organization_id, id)) ---------------------------
do $fk$
declare r record;
begin
  for r in select * from (values ('job_opening'), ('vendor_contact'), ('submission'), ('vendor_requisition_quota'), ('vendor_metric_point')) x(t) loop
    execute (select coalesce(string_agg(format('alter table ats.%I drop constraint %I', r.t, c.conname), '; '), 'select 1')
               from pg_constraint c where c.conrelid = ('ats.' || r.t)::regclass and c.contype = 'f' and c.confrelid = 'mfin.vendor'::regclass);
    execute format('alter table ats.%I add constraint %I foreign key (organization_id, vendor_id) references ats.company (organization_id, id)', r.t, r.t || '_company_fk');
  end loop;
end $fk$;

-- 5 end client on the requirement; a draft needs no company ----------------------------------------------------
alter table ats.job_opening add column client_company_id uuid;
alter table ats.job_opening add constraint job_opening_client_company_fk foreign key (organization_id, client_company_id) references ats.company (organization_id, id);
create index job_opening_client_company_idx on ats.job_opening (organization_id, client_company_id) where client_company_id is not null;
alter table ats.job_opening alter column client_name drop not null;
alter table ats.job_opening add constraint job_opening_client_required_check
  check (status = 'DRAFT' or btrim(coalesce(client_name, '')) <> '' or client_company_id is not null);
grant select (client_company_id) on ats.job_opening to authenticated;   -- 78: columns added later get no select grant unless named

create function ats.tg_job_opening_company() returns trigger language plpgsql security definer set search_path = ats, pg_temp as $$
declare c ats.company%rowtype;
begin
  if new.client_company_id is not null and (tg_op = 'INSERT' or new.client_company_id is distinct from old.client_company_id) then
    select * into c from ats.company where organization_id = new.organization_id and id = new.client_company_id;
    if not found or c.status <> 'ACTIVE' then raise exception 'The client company was not found or is inactive.' using errcode = '23514'; end if;
    if c.company_type = 'VENDOR' then raise exception 'This company is a Vendor only. Make it a Client (or Both) to use it as the end client.' using errcode = '23514'; end if;
    new.client_name := c.name;
  end if;
  if new.vendor_id is not null and (tg_op = 'INSERT' or new.vendor_id is distinct from old.vendor_id) then
    select * into c from ats.company where organization_id = new.organization_id and id = new.vendor_id;
    if not found or c.status <> 'ACTIVE' then raise exception 'The vendor company was not found or is inactive.' using errcode = '23514'; end if;
    if c.company_type = 'CLIENT' then raise exception 'This company is a Client only. Make it a Vendor (or Both) to use it as the staffing vendor.' using errcode = '23514'; end if;
  end if;
  return new;
end $$;
revoke all on function ats.tg_job_opening_company() from public, anon, authenticated;
create trigger job_opening_company_sync before insert or update on ats.job_opening for each row execute function ats.tg_job_opening_company();
create trigger company_role_guard before update of company_type on ats.company for each row execute function ats.tg_company_role_guard();

-- 6 the three commands now ask the Company Master, not the finance vendor table -----------------------------------
select pg_temp.ats101_patch('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)',
  'select 1 from mfin.vendor v where v.id = p_vendor_id and v.organization_id = v_org',
  'select 1 from ats.company c where c.id = p_vendor_id and c.organization_id = v_org and c.status = ''ACTIVE''');
select pg_temp.ats101_patch('ats.fn_record_vendor_metric(uuid,text,date,date,numeric,text)',
  'select 1 from mfin.vendor v where v.organization_id = v_org and v.id = p_vendor_id',
  'select 1 from ats.company c where c.organization_id = v_org and c.id = p_vendor_id and c.status = ''ACTIVE''');
select pg_temp.ats101_patch('ats.fn_check_submission_duplicates(uuid,uuid)',
  '(select v.vendor_name from mfin.vendor v where v.organization_id = v_org and v.id::text = x.vendor_id::text)',
  '(select c.name from ats.company c where c.organization_id = v_org and c.id::text = x.vendor_id::text)', 3);

-- 7 the primary-contact swap -------------------------------------------------------------------------------------
create function ats.fn_set_primary_contact(p_contact_id uuid, p_expected_revision integer)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_VENDOR'], 'UPDATE');
  v_c ats.vendor_contact%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  select * into v_c from ats.vendor_contact where organization_id = v_org and id = p_contact_id for update;
  if not found then raise exception 'Contact not found.' using errcode = 'P0002'; end if;
  if p_expected_revision is distinct from v_c.revision then
    raise exception 'Contact was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if v_c.status <> 'ACTIVE' then raise exception 'An inactive contact cannot be the primary contact.' using errcode = '55000'; end if;
  if v_c.is_primary then
    return jsonb_build_object('entity', to_jsonb(v_c), 'revision', v_c.revision, 'correlation_id', v_corr, 'replayed', true);
  end if;
  perform 1 from ats.vendor_contact where organization_id = v_org and vendor_id = v_c.vendor_id and is_primary for update;
  update ats.vendor_contact set is_primary = false where organization_id = v_org and vendor_id = v_c.vendor_id and is_primary and id <> v_c.id;
  update ats.vendor_contact set is_primary = true where organization_id = v_org and id = v_c.id returning * into v_c;
  return jsonb_build_object('entity', to_jsonb(v_c), 'revision', v_c.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;
alter function ats.fn_set_primary_contact(uuid,integer) owner to postgres;
revoke all on function ats.fn_set_primary_contact(uuid,integer) from public, anon;
grant execute on function ats.fn_set_primary_contact(uuid,integer) to authenticated;

comment on table ats.company is 'ATS Company Master: external clients / vendors / partners of one organization. Not a tenant organization, not a finance record. Existing vendor_id columns hold company ids (same uuid as the finance vendor where mfin_vendor_id is set).';
commit;
notify pgrst, 'reload schema';
