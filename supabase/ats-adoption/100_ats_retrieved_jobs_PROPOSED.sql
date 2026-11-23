-- Druthion ATS "Retrieve jobs": job sources + a temporary queue of retrieved jobs (schema `ats`). PROPOSED -- NOT APPLIED anywhere. Follows 98.
-- Owner decisions 2026-11-17: sources are career pages / RSS feeds the organization lists; Retrieve Jobs fetches them (server side, Edge
-- Function `retrieve-jobs`), and the jobs wait in a temporary queue with the vendor name, phone and email the POSTING itself contains.
--   ats.job_source       the URLs to fetch (https only). Users add a source and switch it on/off; the run bookkeeping columns are written
--                        only by the commands below (column grants).
--   ats.retrieved_job    the queue. Rows are written ONLY by fn_stage_retrieved_jobs (no INSERT grant). A user can only dismiss one
--                        (UPDATE of `status`, QUEUED -> DISCARDED). Rows expire 14 days after they were first retrieved and are purged
--                        by the next fn_retrieval_plan; expired rows are already invisible (read policy).
--   fn_retrieval_plan()                          ATS_OPENING CREATE: purges expired rows, then CLAIMS up to 10 active sources not run in the last
--                                                60 s (stamps last_run_at) and returns them. The claim is the rate limit and stops two runs fetching
--                                                the same source at once. Fetching happens outside the database, on the caller's own session.
--   fn_stage_retrieved_jobs(source, jobs, error) ATS_OPENING CREATE: validates and trims every job, inserts new ones (QUEUED), refreshes
--                                                the ones already QUEUED, leaves DISCARDED ones alone, stamps the source run result. At most
--                                                100 jobs per call and 1000 queued per organization.
-- No rate, pay, document or candidate data is touched. No audit rows: queue rows are temporary and carry retrieved_by / retrieved_at;
-- the audit CHECKs are not changed. The organization-deletion cascade does not know any ats table yet (same gap as 73-99).
begin;

do $pre$
begin
  if to_regclass('ats.job_opening') is null or to_regclass('admin.organization') is null
     or to_regprocedure('ats.fn_guard_79(text[],text)') is null or to_regprocedure('ats.fn_can(text[],text)') is null then
    raise exception 'ATS100_PRECONDITION: the ats core schema, fn_guard_79 or fn_can is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regclass('ats.job_source') is not null or to_regclass('ats.retrieved_job') is not null then
    if to_regclass('ats.job_source') is null or to_regclass('ats.retrieved_job') is null then
      raise exception 'ATS100_PRECONDITION: only one of job_source / retrieved_job exists. Nothing was changed.' using errcode = '55000';
    end if;
  end if;
end $pre$;

create table if not exists ats.job_source (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  label text not null check (btrim(label) <> '' and char_length(label) <= 100),
  url text not null check (url ~ '^https://[^[:space:]/?#]+' and char_length(url) <= 500),
  is_active boolean not null default true,
  last_run_at timestamptz,
  last_status text check (last_status in ('OK','ERROR')),
  last_error text check (char_length(last_error) <= 200),
  last_count integer check (last_count >= 0),
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  unique (organization_id, url),
  unique (organization_id, id)
);

create table if not exists ats.retrieved_job (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  source_id uuid not null,
  external_key text not null check (btrim(external_key) <> '' and char_length(external_key) <= 500),
  title text not null check (btrim(title) <> '' and char_length(title) <= 200),
  location text check (char_length(location) <= 200),
  description text check (char_length(description) <= 4000),
  posted_at timestamptz,
  source_url text check (source_url ~ '^https://' and char_length(source_url) <= 500),
  vendor_name text check (char_length(vendor_name) <= 200),
  vendor_phone text check (char_length(vendor_phone) <= 40),
  vendor_email text check (char_length(vendor_email) <= 254),
  status text not null default 'QUEUED' check (status in ('QUEUED','DISCARDED')),
  retrieved_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  expires_at timestamptz not null default (now() + interval '14 days'),
  retrieved_by uuid,
  unique (organization_id, external_key),
  foreign key (organization_id, source_id) references ats.job_source (organization_id, id) on delete cascade
);
create index if not exists retrieved_job_queue_idx on ats.retrieved_job (organization_id, retrieved_at desc);

-- row level security: the same two restrictive policies every ats table has, plus the read / write policies below ---------------------
do $rls$
declare t text;
begin
  foreach t in array array['job_source','retrieved_job'] loop
    execute format('alter table ats.%I enable row level security', t);
    execute format('alter table ats.%I force row level security', t);
    execute format('revoke all on ats.%I from public, anon, authenticated', t);
    execute format('grant select on ats.%I to authenticated', t);
    execute format('grant all on ats.%I to service_role', t);
    if not exists (select 1 from pg_policy where polrelid = ('ats.' || t)::regclass and polname = 'active_organization_only') then
      execute format('create policy active_organization_only on ats.%I as restrictive for all to authenticated using (organization_id = (select admin.fn_caller_organization_id())) with check (organization_id = (select admin.fn_caller_organization_id()))', t);
    end if;
    if not exists (select 1 from pg_policy where polrelid = ('ats.' || t)::regclass and polname = 'must_change_password_guard') then
      execute format('create policy must_change_password_guard on ats.%I as restrictive for all to authenticated using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true)', t);
    end if;
  end loop;
end $rls$;

-- job_source: read ATS_OPENING; users add and switch sources. Only label / url / is_active are writable (run bookkeeping is not).
grant insert (organization_id, label, url, is_active) on ats.job_source to authenticated;
grant update (label, is_active) on ats.job_source to authenticated;
do $pol$
begin
  if not exists (select 1 from pg_policy where polrelid = 'ats.job_source'::regclass and polname = 'job_source_read') then
    create policy job_source_read on ats.job_source for select to authenticated using ((select ats.fn_can(array['ATS_OPENING'], 'READ')));
  end if;
  if not exists (select 1 from pg_policy where polrelid = 'ats.job_source'::regclass and polname = 'job_source_create') then
    create policy job_source_create on ats.job_source for insert to authenticated with check ((select ats.fn_can(array['ATS_OPENING'], 'CREATE')));
  end if;
  if not exists (select 1 from pg_policy where polrelid = 'ats.job_source'::regclass and polname = 'job_source_update') then
    create policy job_source_update on ats.job_source for update to authenticated
      using ((select ats.fn_can(array['ATS_OPENING'], 'UPDATE'))) with check ((select ats.fn_can(array['ATS_OPENING'], 'UPDATE')));
  end if;
  -- retrieved_job: read ATS_OPENING while not expired; the only client write is dismissing a queued job.
  if not exists (select 1 from pg_policy where polrelid = 'ats.retrieved_job'::regclass and polname = 'retrieved_job_read') then
    create policy retrieved_job_read on ats.retrieved_job for select to authenticated
      using (expires_at > now() and (select ats.fn_can(array['ATS_OPENING'], 'READ')));
  end if;
  if not exists (select 1 from pg_policy where polrelid = 'ats.retrieved_job'::regclass and polname = 'retrieved_job_dismiss') then
    create policy retrieved_job_dismiss on ats.retrieved_job for update to authenticated
      using (status = 'QUEUED' and expires_at > now() and (select ats.fn_can(array['ATS_OPENING'], 'UPDATE')))
      with check (status = 'DISCARDED' and (select ats.fn_can(array['ATS_OPENING'], 'UPDATE')));
  end if;
end $pol$;
grant update (status) on ats.retrieved_job to authenticated;

-- commands ----------------------------------------------------------------------------------------------------------------------------
create or replace function ats.fn_retrieval_plan()
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_OPENING'], 'CREATE');
  v_active integer; v_sources jsonb;
begin
  delete from ats.retrieved_job where organization_id = v_org and expires_at <= now();
  select count(*) into v_active from ats.job_source where organization_id = v_org and is_active;
  with claim as (
    select s.id from ats.job_source s
     where s.organization_id = v_org and s.is_active and (s.last_run_at is null or s.last_run_at < now() - interval '60 seconds')
     order by s.last_run_at nulls first, s.created_at limit 10 for update skip locked),
  upd as (
    update ats.job_source s set last_run_at = now() from claim where s.id = claim.id
    returning s.id, s.label, s.url)
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'label', label, 'url', url) order by label), '[]'::jsonb) into v_sources from upd;
  return jsonb_build_object('sources', v_sources, 'active_sources', v_active);
end $$;

create or replace function ats.fn_stage_retrieved_jobs(p_source_id uuid, p_jobs jsonb, p_error text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_OPENING'], 'CREATE');
  v_uid uuid := auth.uid();
  v_src ats.job_source%rowtype;
  v_n integer; v_queued bigint; v_inserted integer := 0; v_refreshed integer := 0; v_skipped integer := 0;
  j jsonb; v_key text; v_title text; v_phone text; v_email text; v_url text; v_posted timestamptz; v_was_insert boolean;
begin
  select * into v_src from ats.job_source where organization_id = v_org and id = p_source_id for update;
  if not found then raise exception 'Job source not found.' using errcode = 'P0002'; end if;
  if p_jobs is null or jsonb_typeof(p_jobs) <> 'array' then raise exception 'The retrieved jobs must be a list.' using errcode = '23514'; end if;
  v_n := jsonb_array_length(p_jobs);
  if v_n > 100 then raise exception 'At most 100 jobs can be staged at once.' using errcode = '23514'; end if;
  select count(*) into v_queued from ats.retrieved_job where organization_id = v_org and status = 'QUEUED' and expires_at > now();
  if v_queued + v_n > 1000 then raise exception 'The retrieved queue is full; dismiss some jobs first.' using errcode = '55000'; end if;

  for j in select value from jsonb_array_elements(p_jobs) loop
    v_key := left(nullif(btrim(coalesce(j->>'external_key', '')), ''), 500);
    v_title := left(nullif(btrim(coalesce(j->>'title', '')), ''), 200);
    if jsonb_typeof(j) <> 'object' or v_key is null or v_title is null then v_skipped := v_skipped + 1; continue; end if;
    v_email := lower(nullif(btrim(coalesce(j->>'vendor_email', '')), ''));
    if v_email is not null and (char_length(v_email) > 254 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$') then v_email := null; end if;
    v_phone := nullif(btrim(coalesce(j->>'vendor_phone', '')), '');
    if v_phone is not null and (char_length(v_phone) > 40 or v_phone !~ '^[0-9+().x[:space:]-]+$') then v_phone := null; end if;
    v_url := nullif(btrim(coalesce(j->>'source_url', '')), '');
    if v_url is not null and (v_url !~ '^https://' or char_length(v_url) > 500) then v_url := null; end if;

    v_posted := null;
    begin v_posted := (j->>'posted_at')::timestamptz; exception when others then v_posted := null; end;   -- a bad date is dropped, not fatal

    insert into ats.retrieved_job (organization_id, source_id, external_key, title, location, description, posted_at, source_url, vendor_name, vendor_phone, vendor_email, retrieved_by)
    values (v_org, v_src.id, v_key, v_title, left(nullif(btrim(coalesce(j->>'location', '')), ''), 200), left(nullif(btrim(coalesce(j->>'description', '')), ''), 4000),
            v_posted, v_url,
            left(nullif(btrim(coalesce(j->>'vendor_name', '')), ''), 200), v_phone, v_email, v_uid)
    on conflict (organization_id, external_key) do update
       set last_seen_at = now(), title = excluded.title, location = excluded.location, description = excluded.description, posted_at = excluded.posted_at,
           source_url = excluded.source_url, vendor_name = excluded.vendor_name, vendor_phone = excluded.vendor_phone, vendor_email = excluded.vendor_email
     where ats.retrieved_job.status = 'QUEUED'
    returning (xmax = 0) into v_was_insert;
    if v_was_insert is null then v_skipped := v_skipped + 1;          -- a DISCARDED row stays discarded
    elsif v_was_insert then v_inserted := v_inserted + 1;
    else v_refreshed := v_refreshed + 1; end if;
  end loop;

  update ats.job_source set last_run_at = now(), last_status = case when nullif(btrim(coalesce(p_error, '')), '') is null then 'OK' else 'ERROR' end,
         last_error = left(nullif(btrim(coalesce(p_error, '')), ''), 200), last_count = v_inserted + v_refreshed
   where organization_id = v_org and id = v_src.id;
  return jsonb_build_object('inserted', v_inserted, 'refreshed', v_refreshed, 'skipped', v_skipped);
end $$;

do $own$
declare s text;
begin
  foreach s in array array['ats.fn_retrieval_plan()', 'ats.fn_stage_retrieved_jobs(uuid,jsonb,text)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
end $own$;

commit;
