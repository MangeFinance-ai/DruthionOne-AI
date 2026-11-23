-- Druthion One / MFin Build Playbook C14b-2 — the account crosswalk: old system's account codes → MFin accounts.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b2_01_account_crosswalk_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b2_01_account_crosswalk_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b2_01_account_crosswalk_TEST.sql
--
-- ⚠️ SQL EDITOR: this file creates one table and enables RLS on it itself; either "Run" choice is fine.
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. No business record, no journal.
-- ⚠️ Applies after C14b-1. Changes no existing object.
--
-- ============================================================================
-- WHAT AND WHY (P9 §3 step 2; C14b item 3)
-- ============================================================================
-- A migration's source trial balance names the OLD system's accounts. The crosswalk says, per organization and
-- accounting book, where each old code goes: MAPPED to one MFin account, UNMAPPED (still to decide; the review queue),
-- or IGNORED (deliberately left out, e.g. an old suspense account with a zero balance). The browser applies it before
-- staging (opening-tb rows carry MFin codes); C14b-4's Compare uses it to place the source trial balance's per-account
-- balances against MFin's.
--
--   mfin.account_crosswalk                  one row per (organization, book, old code, case-insensitive)
--   fn_mfin_crosswalk_save(p)       IMPORT on MFIN_ADM_IMPORT   all-or-nothing upsert of entries; CROSSWALK_SAVED
--   fn_mfin_crosswalk_list(q)       READ on MFIN_ADM_IMPORT     the book's entries
--   fn_mfin_crosswalk_review_queue(q) READ on MFIN_ADM_IMPORT   UNMAPPED entries and MAPPED ones whose account no longer
--                                                               accepts postings
--
-- ============================================================================
-- RULES AND DECISIONS (flagged)
-- ============================================================================
--   D1  A MAPPED entry points at an account of the book's own legal entity's chart that is ACTIVE and accepts postings
--       (allow_posting): a balance can only sit on a postable account. Control accounts (1100, 2000) ARE allowed: the
--       source's receivable and payable balances map to them (C14b-4 check b/c). A trigger enforces this on every
--       insert and update, so no path can store a crosswalk entry that points elsewhere.
--   D2  status MAPPED ⇔ an account is given; UNMAPPED and IGNORED carry no account.
--   D3  Save is all-or-nothing: every entry is checked first and every problem is reported in one refusal (23514);
--       nothing is written unless all entries are valid. ≤ 5,000 entries a call.
--   D4  Idempotency (L16) is by content: re-sending the same entries changes nothing and writes no audit row, so a
--       retried call is safe without a request key. An entry may carry expectedVersion; a stale one is refused (40001).
--   D5  Entries are never deleted; an old code that should not count is marked IGNORED. Per-organization advisory lock.
--   D6  Saving needs IMPORT on MFIN_ADM_IMPORT (as saved mappings, C14b-1 D1); reading needs READ on MFIN_ADM_IMPORT.
--   D7  The book is given by bookCode, resolved with the live mfin.fn_mfin_resolve_book (blank = the organization's
--       primary book), as every report does.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_missing text;
begin
  if to_regclass('mfin.account_crosswalk') is not null then raise exception 'C14b-2 preflight: mfin.account_crosswalk already exists. Nothing was changed.'; end if;
  select string_agg(f, ', ') into v_missing
  from unnest(array['fn_mfin_crosswalk_save', 'fn_mfin_crosswalk_list', 'fn_mfin_crosswalk_review_queue', 'fn_mfin_crosswalk_json',
                    'fn_mfin_guard_account_crosswalk', 'fn_mfin_guard_account_crosswalk_no_delete']) f
  where exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = f);
  if v_missing is not null then raise exception 'C14b-2 preflight: function(s) already exist: %. Nothing was changed.', v_missing; end if;
  if to_regclass('mfin.import_mapping') is null then raise exception 'C14b-2 preflight: C14b-1 is not applied. Nothing was changed.'; end if;
  select string_agg(x.s || '.' || x.f, ', ') into v_missing
  from (values ('mfin', 'fn_mfin_resolve_book'), ('mfin', 'fn_mfin_write_org'), ('mfin', 'fn_mfin_read_org'), ('mfin', 'fn_mfin_privileged_orgs'),
               ('mfin', 'fn_mfin_assert_payload_keys'), ('mfin', 'fn_mfin_log_audit_event'),
               ('admin', 'fn_caller_organization_id'), ('admin', 'fn_session_must_change_password')) as x(s, f)
  where not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = x.s and p.proname = x.f);
  if v_missing is not null then raise exception 'C14b-2 preflight: function(s) not found: %. Nothing was changed.', v_missing; end if;
  select string_agg(e.t || '.' || e.c, ', ') into v_missing
  from (values ('accounting_book', 'id'), ('accounting_book', 'organization_id'), ('accounting_book', 'legal_entity_id'),
               ('chart_of_accounts', 'id'), ('chart_of_accounts', 'legal_entity_id'),
               ('account', 'id'), ('account', 'account_code'), ('account', 'chart_of_accounts_id'), ('account', 'status'), ('account', 'allow_posting')) as e(t, c)
  where not exists (select 1 from information_schema.columns ic where ic.table_schema = 'mfin' and ic.table_name = e.t and ic.column_name = e.c);
  if v_missing is not null then raise exception 'C14b-2 preflight (schema drift): column(s) not found: mfin.%. Nothing was changed.', v_missing; end if;
end $$;

-- ============================================================================
-- PART 2 — Table, guards, RLS.
-- ============================================================================
create table mfin.account_crosswalk (
  id                 uuid primary key default gen_random_uuid(),
  organization_id    bigint not null references admin.organization (organization_id),
  accounting_book_id uuid not null references mfin.accounting_book (id),
  source_code        text not null check (btrim(source_code) = source_code and source_code <> '' and length(source_code) <= 60 and source_code !~ '[[:cntrl:]]'),
  source_name        text check (source_name is null or length(source_name) <= 200),
  status             text not null check (status in ('MAPPED', 'UNMAPPED', 'IGNORED')),
  account_id         uuid references mfin.account (id),
  note               text check (note is null or length(note) <= 500),
  version            integer not null default 1 check (version >= 1),
  created_at         timestamptz not null default now(),
  created_by         uuid not null,
  updated_at         timestamptz not null default now(),
  updated_by         uuid not null,
  constraint chk_mfin_account_crosswalk_mapped check ((status = 'MAPPED') = (account_id is not null))
);
create unique index uq_mfin_account_crosswalk_code on mfin.account_crosswalk (organization_id, accounting_book_id, upper(source_code));
create index idx_mfin_account_crosswalk_book_status on mfin.account_crosswalk (accounting_book_id, status);
create index idx_mfin_account_crosswalk_account on mfin.account_crosswalk (account_id);
comment on table mfin.account_crosswalk is
  'C14b-2: old system account code → MFin account (MAPPED), or UNMAPPED / IGNORED, per organization and book. Written only by fn_mfin_crosswalk_save. Never deleted.';

-- D1: the book is the organization's; a mapped account is in the book's legal entity's chart, ACTIVE and postable.
create or replace function mfin.fn_mfin_guard_account_crosswalk()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare b record; a record;
begin
  select ab.organization_id, ab.legal_entity_id into b from mfin.accounting_book ab where ab.id = new.accounting_book_id;
  if b.organization_id is distinct from new.organization_id then
    raise exception 'That accounting book is not this organization''s.' using errcode = 'foreign_key_violation';
  end if;
  if new.account_id is not null then
    select x.account_code, x.status, x.allow_posting, c.legal_entity_id into a
    from mfin.account x join mfin.chart_of_accounts c on c.id = x.chart_of_accounts_id where x.id = new.account_id;
    if a.legal_entity_id is distinct from b.legal_entity_id then
      raise exception 'Account % is not in this book''s chart of accounts.', coalesce(a.account_code, new.account_id::text) using errcode = 'foreign_key_violation';
    end if;
    if a.status <> 'ACTIVE' or not coalesce(a.allow_posting, false) then
      raise exception 'Account % does not accept postings (inactive or a heading); map the old code to an account under it.', a.account_code using errcode = '23514';
    end if;
  end if;
  return new;
end;
$function$;
revoke all on function mfin.fn_mfin_guard_account_crosswalk() from public, anon, authenticated;
create trigger trg_mfin_account_crosswalk_guard before insert or update on mfin.account_crosswalk
  for each row execute function mfin.fn_mfin_guard_account_crosswalk();

create or replace function mfin.fn_mfin_guard_account_crosswalk_no_delete()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
begin
  raise exception 'Crosswalk entries are never deleted; mark an old code IGNORED instead.' using errcode = '42501';
end;
$function$;
revoke all on function mfin.fn_mfin_guard_account_crosswalk_no_delete() from public, anon, authenticated;
create trigger trg_mfin_account_crosswalk_no_delete before delete on mfin.account_crosswalk
  for each row execute function mfin.fn_mfin_guard_account_crosswalk_no_delete();

alter table mfin.account_crosswalk enable row level security;
create policy mfin_account_crosswalk_active_organization_only on mfin.account_crosswalk
  as restrictive for all to authenticated using (organization_id = admin.fn_caller_organization_id());
create policy mfin_account_crosswalk_must_change_password_guard on mfin.account_crosswalk
  as restrictive for all to authenticated using (admin.fn_session_must_change_password() is not true);
create policy mfin_account_crosswalk_select on mfin.account_crosswalk
  as permissive for select to authenticated using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ADM_IMPORT'], 'READ')));
revoke all on mfin.account_crosswalk from public, anon, authenticated;
grant select on mfin.account_crosswalk to authenticated;

-- ============================================================================
-- PART 3 — Functions.
-- ============================================================================
create or replace function mfin.fn_mfin_crosswalk_json(p_id uuid)
returns jsonb
language sql
stable
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
  select jsonb_build_object('entryId', x.id, 'bookCode', to_jsonb(ab) ->> 'book_code', 'sourceCode', x.source_code, 'sourceName', x.source_name,
           'status', x.status, 'accountId', x.account_id, 'accountCode', a.account_code, 'accountName', to_jsonb(a) ->> 'account_name',
           'note', x.note, 'version', x.version, 'updatedAt', x.updated_at, 'updatedBy', x.updated_by)
  from mfin.account_crosswalk x
  join mfin.accounting_book ab on ab.id = x.accounting_book_id
  left join mfin.account a on a.id = x.account_id
  where x.id = p_id
$function$;
revoke all on function mfin.fn_mfin_crosswalk_json(uuid) from public, anon, authenticated;

create or replace function mfin.fn_mfin_crosswalk_save(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_book uuid;
  v_le uuid;
  v_entries jsonb;
  v_problems text[] := '{}';
  v_seen text[] := '{}';
  e record;
  v_code text;
  v_status text;
  v_acct uuid;
  v_acct_ok boolean;
  x record;
  v_created int := 0;
  v_updated int := 0;
  v_unchanged int := 0;
  v_ids uuid[] := '{}';
  v_id uuid;
  v_plan jsonb := '[]'::jsonb;
  p jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['bookCode', 'entries'], 'The crosswalk');
  -- Authenticated, active app user, active organization, IMPORT on MFIN_ADM_IMPORT (D6).
  v_org := mfin.fn_mfin_write_org('MFIN_ADM_IMPORT', 'IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  if admin.fn_caller_organization_id() is distinct from v_org then
    raise exception 'The current session has no organization.' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('mfin.account_crosswalk:' || v_org, 0));   -- D5
  v_book := mfin.fn_mfin_resolve_book(v_org, p_payload->>'bookCode');
  if v_book is null then raise exception 'This organization has no accounting book. Run MFIN setup first.' using errcode = 'P0002'; end if;
  select ab.legal_entity_id into v_le from mfin.accounting_book ab where ab.id = v_book;

  v_entries := p_payload->'entries';
  if v_entries is null or jsonb_typeof(v_entries) <> 'array' or jsonb_array_length(v_entries) = 0 then
    raise exception 'entries must be a non-empty list.' using errcode = 'invalid_parameter_value';
  end if;
  if jsonb_array_length(v_entries) > 5000 then raise exception 'At most 5,000 entries can be saved at once.' using errcode = 'invalid_parameter_value'; end if;

  -- Check every entry first (D3).
  for e in select value as v, ordinality as n from jsonb_array_elements(v_entries) with ordinality loop
    if jsonb_typeof(e.v) <> 'object' then v_problems := v_problems || format('entry %s is not an object', e.n); continue; end if;
    begin
      perform mfin.fn_mfin_assert_payload_keys(e.v, array['sourceCode', 'sourceName', 'accountCode', 'status', 'note', 'expectedVersion'], 'A crosswalk entry');
    exception when others then v_problems := v_problems || format('entry %s: %s', e.n, sqlerrm); continue;
    end;
    v_code := nullif(btrim(coalesce(e.v->>'sourceCode', '')), '');
    if v_code is null then v_problems := v_problems || format('entry %s: sourceCode is required', e.n); continue; end if;
    if length(v_code) > 60 or v_code ~ '[[:cntrl:]]' then v_problems := v_problems || format('entry %s (%s): sourceCode is at most 60 characters without control characters', e.n, v_code); continue; end if;
    if upper(v_code) = any (v_seen) then v_problems := v_problems || format('entry %s (%s): the same old code appears twice in this save', e.n, v_code); continue; end if;
    v_seen := v_seen || upper(v_code);
    v_status := upper(coalesce(nullif(btrim(coalesce(e.v->>'status', '')), ''), case when nullif(btrim(coalesce(e.v->>'accountCode', '')), '') is not null then 'MAPPED' else 'UNMAPPED' end));
    if v_status not in ('MAPPED', 'UNMAPPED', 'IGNORED') then v_problems := v_problems || format('entry %s (%s): status must be MAPPED, UNMAPPED or IGNORED', e.n, v_code); continue; end if;
    v_acct := null;
    if v_status = 'MAPPED' then
      if nullif(btrim(coalesce(e.v->>'accountCode', '')), '') is null then
        v_problems := v_problems || format('entry %s (%s): a MAPPED entry needs an accountCode', e.n, v_code); continue;
      end if;
      select a.id, a.status = 'ACTIVE' and coalesce(a.allow_posting, false) into v_acct, v_acct_ok
      from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
      where c.legal_entity_id = v_le and upper(a.account_code) = upper(btrim(e.v->>'accountCode'))
      order by (a.status = 'ACTIVE') desc limit 1;
      if v_acct is null then v_problems := v_problems || format('entry %s (%s): account %s is not in this book''s chart of accounts', e.n, v_code, e.v->>'accountCode'); continue; end if;
      if not v_acct_ok then v_problems := v_problems || format('entry %s (%s): account %s does not accept postings (inactive or a heading)', e.n, v_code, e.v->>'accountCode'); continue; end if;
    elsif nullif(btrim(coalesce(e.v->>'accountCode', '')), '') is not null then
      v_problems := v_problems || format('entry %s (%s): a %s entry cannot name an account', e.n, v_code, v_status); continue;
    end if;
    if length(e.v->>'sourceName') > 200 or length(e.v->>'note') > 500 then
      v_problems := v_problems || format('entry %s (%s): sourceName is at most 200 characters and note at most 500', e.n, v_code); continue;
    end if;
    select * into x from mfin.account_crosswalk c where c.organization_id = v_org and c.accounting_book_id = v_book and upper(c.source_code) = upper(v_code) for update;
    if e.v ? 'expectedVersion' and (x.id is null or (e.v->>'expectedVersion')::int is distinct from x.version) then
      v_problems := v_problems || format('entry %s (%s): changed by someone else (version %s now, %s expected)', e.n, v_code, coalesce(x.version::text, 'none'), e.v->>'expectedVersion');
      continue;
    end if;
    v_plan := v_plan || jsonb_build_array(jsonb_build_object('id', x.id, 'code', v_code, 'name', nullif(btrim(coalesce(e.v->>'sourceName', '')), ''),
                'status', v_status, 'account', v_acct, 'note', nullif(btrim(coalesce(e.v->>'note', '')), '')));
  end loop;
  if cardinality(v_problems) > 0 then
    raise exception 'The crosswalk was not saved (% problem(s)): %.', cardinality(v_problems), array_to_string(v_problems[1:20], '; ')
      using errcode = case when exists (select 1 from unnest(v_problems) t where t like '%changed by someone else%') then '40001' else '23514' end;
  end if;

  -- Write (all entries valid).
  for p in select * from jsonb_array_elements(v_plan) loop
    if p->>'id' is null then
      insert into mfin.account_crosswalk (organization_id, accounting_book_id, source_code, source_name, status, account_id, note, created_by, updated_by)
      values (v_org, v_book, p->>'code', p->>'name', p->>'status', (p->>'account')::uuid, p->>'note', v_actor, v_actor)
      returning id into v_id;
      v_created := v_created + 1;
    else
      v_id := (p->>'id')::uuid;
      update mfin.account_crosswalk c
         set source_name = coalesce(p->>'name', c.source_name), status = p->>'status', account_id = (p->>'account')::uuid,
             note = coalesce(p->>'note', c.note), version = c.version + 1, updated_at = now(), updated_by = v_actor
       where c.id = v_id
         and (c.status <> p->>'status' or c.account_id is distinct from (p->>'account')::uuid
              or (p->>'name' is not null and c.source_name is distinct from p->>'name')
              or (p->>'note' is not null and c.note is distinct from p->>'note'));
      if found then v_updated := v_updated + 1; else v_unchanged := v_unchanged + 1; end if;
    end if;
    v_ids := v_ids || v_id;
  end loop;

  if v_created + v_updated > 0 then
    perform mfin.fn_mfin_log_audit_event('CROSSWALK_SAVED', 'accounting_book', v_book,
      jsonb_build_object('created', v_created, 'updated', v_updated, 'unchanged', v_unchanged));
  end if;
  return jsonb_build_object('outcome', 'SAVED', 'created', v_created, 'updated', v_updated, 'unchanged', v_unchanged,
    'rows', (select jsonb_agg(mfin.fn_mfin_crosswalk_json(i) order by o) from unnest(v_ids) with ordinality as u(i, o)));
end;
$function$;

create or replace function mfin.fn_mfin_crosswalk_list(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_book uuid; v_status text; v_page int; v_size int; v_total bigint; v_rows jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['bookCode', 'status', 'page', 'pageSize'], 'The crosswalk query');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_book := mfin.fn_mfin_resolve_book(v_org, p_query->>'bookCode');
  if v_book is null then return jsonb_build_object('rows', '[]'::jsonb, 'total', 0, 'page', 1, 'pageSize', 0); end if;
  v_status := upper(nullif(btrim(coalesce(p_query->>'status', '')), ''));
  v_page := greatest(coalesce((p_query->>'page')::int, 1), 1);
  v_size := least(greatest(coalesce((p_query->>'pageSize')::int, 200), 1), 1000);
  select count(*) into v_total from mfin.account_crosswalk c where c.organization_id = v_org and c.accounting_book_id = v_book and (v_status is null or c.status = v_status);
  select coalesce(jsonb_agg(mfin.fn_mfin_crosswalk_json(x.id) order by x.k, x.id), '[]'::jsonb) into v_rows
  from (select c.id, upper(c.source_code) as k from mfin.account_crosswalk c
        where c.organization_id = v_org and c.accounting_book_id = v_book and (v_status is null or c.status = v_status)
        order by upper(c.source_code), c.id limit v_size offset (v_page - 1) * v_size) x;
  return jsonb_build_object('rows', v_rows, 'total', v_total, 'page', v_page, 'pageSize', v_size);
end;
$function$;

create or replace function mfin.fn_mfin_crosswalk_review_queue(p_query jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_org bigint; v_book uuid; v_rows jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(coalesce(p_query, '{}'::jsonb), array['bookCode'], 'The review-queue query');
  -- Authenticated, active app user, active organization, READ on MFIN_ADM_IMPORT.
  v_org := mfin.fn_mfin_read_org('MFIN_ADM_IMPORT');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  v_book := mfin.fn_mfin_resolve_book(v_org, p_query->>'bookCode');
  select coalesce(jsonb_agg(mfin.fn_mfin_crosswalk_json(q.id) || jsonb_build_object('reason', q.reason) order by q.k, q.id), '[]'::jsonb) into v_rows
  from (select c.id, upper(c.source_code) as k,
               case when c.status = 'UNMAPPED' then 'UNMAPPED' else 'ACCOUNT_NO_LONGER_POSTABLE' end as reason
        from mfin.account_crosswalk c left join mfin.account a on a.id = c.account_id
        where c.organization_id = v_org and c.accounting_book_id = v_book
          and (c.status = 'UNMAPPED' or (c.status = 'MAPPED' and (a.status <> 'ACTIVE' or not coalesce(a.allow_posting, false))))) q;
  return jsonb_build_object('rows', v_rows, 'total', jsonb_array_length(v_rows));
end;
$function$;

comment on function mfin.fn_mfin_crosswalk_save(jsonb) is 'C14b-2: all-or-nothing upsert of account crosswalk entries for a book (IMPORT on MFIN_ADM_IMPORT); CROSSWALK_SAVED.';
comment on function mfin.fn_mfin_crosswalk_list(jsonb) is 'C14b-2: a book''s crosswalk entries (READ on MFIN_ADM_IMPORT).';
comment on function mfin.fn_mfin_crosswalk_review_queue(jsonb) is 'C14b-2: entries needing a decision: UNMAPPED, or MAPPED to an account that no longer accepts postings (READ on MFIN_ADM_IMPORT).';
revoke all on function mfin.fn_mfin_crosswalk_save(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_crosswalk_list(jsonb) from public, anon;
revoke all on function mfin.fn_mfin_crosswalk_review_queue(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_crosswalk_save(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_crosswalk_list(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_crosswalk_review_queue(jsonb) to authenticated;

-- ============================================================================
-- PART 4 — Closing assertions.
-- ============================================================================
do $$
declare v_bad text;
begin
  if not (select relrowsecurity from pg_class where oid = 'mfin.account_crosswalk'::regclass)
     or (select count(*) from pg_policies where schemaname = 'mfin' and tablename = 'account_crosswalk') <> 3
     or has_table_privilege('authenticated', 'mfin.account_crosswalk', 'insert') or has_table_privilege('authenticated', 'mfin.account_crosswalk', 'update')
     or has_table_privilege('authenticated', 'mfin.account_crosswalk', 'delete') or has_table_privilege('anon', 'mfin.account_crosswalk', 'select') then
    raise exception 'RLS / table privileges are wrong on mfin.account_crosswalk.';
  end if;
  select string_agg(p.proname, ', ') into v_bad
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and (p.proname like 'fn_mfin_crosswalk%' or p.proname like 'fn_mfin_guard_account_crosswalk%')
    and (not p.prosecdef or not exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
         or has_function_privilege('anon', p.oid, 'execute')
         or has_function_privilege('authenticated', p.oid, 'execute') <> (p.proname in ('fn_mfin_crosswalk_save', 'fn_mfin_crosswalk_list', 'fn_mfin_crosswalk_review_queue')));
  if v_bad is not null then raise exception 'Function attributes or execute grants are wrong on: %.', v_bad; end if;
  if (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'mfin' and (p.proname like 'fn_mfin_crosswalk%' or p.proname like 'fn_mfin_guard_account_crosswalk%')) <> 6 then
    raise exception 'Expected 6 C14b-2 functions.';
  end if;
  raise notice 'C14b-2 applied: mfin.account_crosswalk and its save / list / review-queue functions.';
end $$;

notify pgrst, 'reload schema';

commit;
