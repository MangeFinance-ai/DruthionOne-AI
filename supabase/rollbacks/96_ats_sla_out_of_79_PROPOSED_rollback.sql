-- 96_ats_sla_out_of_79_PROPOSED_rollback.sql
-- Inverse of 96: recreates what 96 dropped. ats.sla_clock comes back EMPTY (the rows 96 deleted are gone for good); the eight SLA
-- functions come back with 79's text, owner and ACL; the audit CHECKs are re-widened to the 94 text when they are exactly the 96
-- text. A re-run is a no-op (everything is create-if-absent / create or replace). Run it before 95's and 94's rollbacks.
begin;

create function pg_temp.ats96_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats96_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

-- table, exactly as the core migration (20261113224424) made it
do $tbl$
begin
  if to_regclass('ats.sla_clock') is null then
    create table ats.sla_clock (
      id uuid primary key default gen_random_uuid(),
      organization_id bigint not null references admin.organization(organization_id),
      entity_type text not null check (entity_type in ('OPENING','SUBMISSION','INTERVIEW_FEEDBACK','VENDOR_RESPONSE')),
      entity_id uuid not null,
      starts_at timestamptz not null,
      due_at timestamptz not null,
      paused_at timestamptz,
      completed_at timestamptz,
      state text not null default 'HEALTHY' check (state in ('HEALTHY','WARNING','CRITICAL','BREACHED','COMPLETED','PAUSED')),
      revision integer not null default 1,
      unique (organization_id, entity_type, entity_id),
      check (starts_at < due_at)
    );
    create index sla_clock_open_due_idx on ats.sla_clock (organization_id, due_at) where completed_at is null;
    -- the core migration's row-level-security loop, for this one table (read codes as there, no write policies)
    alter table ats.sla_clock enable row level security;
    alter table ats.sla_clock force row level security;
    revoke all on ats.sla_clock from public, anon, authenticated;
    grant select on ats.sla_clock to authenticated;
    grant all on ats.sla_clock to service_role;
    create policy active_organization_only on ats.sla_clock as restrictive for all to authenticated
      using (organization_id = (select admin.fn_caller_organization_id())) with check (organization_id = (select admin.fn_caller_organization_id()));
    create policy must_change_password_guard on ats.sla_clock as restrictive for all to authenticated
      using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
    create policy sla_clock_read on ats.sla_clock for select to authenticated
      using ((select ats.fn_can('{ATS_DASHBOARD,ATS_OPENING,ATS_SUBMISSION,ATS_INTERVIEW,ATS_VENDOR,ATS_REPORT}'::text[], 'READ')));
  end if;
end $tbl$;

-- functions: 79's section 6, verbatim (supabase/ats-adoption/79_ats_write_paths_PROPOSED.sql)
-- 6 J5 SLA clocks ----------------------------------------------------------------------------------------
-- No per-tick writes: the state is derived. Commands store the state derived at write time; the read function
-- recomputes it at read time.
-- THRESHOLDS (controller default, flagged for owner review -- change them HERE only):
--   COMPLETED if completed_at set; else PAUSED if paused_at set; else BREACHED when now > due_at;
--   else CRITICAL from 90% of the starts_at..due_at window elapsed, WARNING from 75%, else HEALTHY.
create or replace function ats.fn_sla_state(p_starts_at timestamptz, p_due_at timestamptz, p_paused_at timestamptz,
  p_completed_at timestamptz, p_now timestamptz)
returns text language sql immutable set search_path = '' as $$
  select case
    when p_completed_at is not null then 'COMPLETED'
    when p_paused_at is not null then 'PAUSED'
    when p_now > p_due_at then 'BREACHED'
    when extract(epoch from p_now - p_starts_at) >= 0.90 * extract(epoch from p_due_at - p_starts_at) then 'CRITICAL'
    when extract(epoch from p_now - p_starts_at) >= 0.75 * extract(epoch from p_due_at - p_starts_at) then 'WARNING'
    else 'HEALTHY' end
$$;

-- entity_type -> interface (OPENING->ATS_OPENING; SUBMISSION, VENDOR_RESPONSE->ATS_SUBMISSION; INTERVIEW_FEEDBACK->ATS_INTERVIEW).
create or replace function ats.fn_sla_interface_79(p_entity_type text)
returns text language sql immutable set search_path = '' as $$
  select case p_entity_type when 'OPENING' then 'ATS_OPENING' when 'SUBMISSION' then 'ATS_SUBMISSION'
                            when 'VENDOR_RESPONSE' then 'ATS_SUBMISSION' when 'INTERVIEW_FEEDBACK' then 'ATS_INTERVIEW' end
$$;

-- Start: privilege <interface>:CREATE. The entity must exist in the caller's organization (OPENING->ats.job_opening,
-- SUBMISSION and VENDOR_RESPONSE->ats.submission, INTERVIEW_FEEDBACK->ats.interview). Identical replay (same
-- starts_at and due_at) returns the existing clock; anything else for an existing clock -> 55000.
create or replace function ats.fn_start_sla_clock(p_entity_type text, p_entity_id uuid, p_starts_at timestamptz, p_due_at timestamptz)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint;
  v_uid uuid := auth.uid();
  v_c ats.sla_clock%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  v_org := ats.fn_guard_79(null, null);
  if p_entity_type is null or ats.fn_sla_interface_79(p_entity_type) is null then
    raise exception 'Unknown SLA entity type.' using errcode = '23514';
  end if;
  perform ats.fn_guard_79(array[ats.fn_sla_interface_79(p_entity_type)], 'CREATE');
  if not (case p_entity_type
           when 'OPENING' then exists (select 1 from ats.job_opening j where j.organization_id = v_org and j.id = p_entity_id)
           when 'INTERVIEW_FEEDBACK' then exists (select 1 from ats.interview i where i.organization_id = v_org and i.id = p_entity_id)
           else exists (select 1 from ats.submission s where s.organization_id = v_org and s.id = p_entity_id) end) then
    raise exception 'SLA entity not found.' using errcode = 'P0002';
  end if;
  if p_starts_at is null or p_due_at is null or p_starts_at >= p_due_at then
    raise exception 'starts_at must be before due_at.' using errcode = '23514';
  end if;

  insert into ats.sla_clock (organization_id, entity_type, entity_id, starts_at, due_at, state)
  values (v_org, p_entity_type, p_entity_id, p_starts_at, p_due_at, ats.fn_sla_state(p_starts_at, p_due_at, null, null, now()))
  on conflict (organization_id, entity_type, entity_id) do nothing
  returning * into v_c;
  if not found then
    select * into v_c from ats.sla_clock
     where organization_id = v_org and entity_type = p_entity_type and entity_id = p_entity_id;
    if v_c.starts_at = p_starts_at and v_c.due_at = p_due_at then
      return jsonb_build_object('entity', to_jsonb(v_c), 'revision', v_c.revision, 'correlation_id', v_corr, 'replayed', true);
    end if;
    raise exception 'An SLA clock already exists for this entity.' using errcode = '55000';
  end if;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'SLA_CLOCK', v_c.id, 'SLA_CLOCK_STARTED', v_uid, v_corr,
          jsonb_build_object('clock_id', v_c.id, 'entity_type', p_entity_type, 'entity_id', p_entity_id,
                             'from_state', null, 'to_state', v_c.state));
  return jsonb_build_object('entity', to_jsonb(v_c), 'revision', v_c.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- Pause / resume / complete share one body. Privilege <interface of the clock's entity_type>:UPDATE. To avoid telling
-- an unprivileged caller whether a clock exists, the caller must first hold UPDATE on at least one SLA interface (42501),
-- then the clock is read unlocked (P0002), the clock-specific privilege is checked (42501), and only then locked.
--   PAUSE:    running (not paused, not completed) -> paused_at = now(), state PAUSED.
--   RESUME:   paused, not completed -> due_at += now() - paused_at, paused_at = null, state recomputed.
--   COMPLETE: not completed -> completed_at = now(), paused_at = null, state COMPLETED.
create or replace function ats.fn_sla_command_79(p_clock_id uuid, p_expected_revision integer, p_command text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_OPENING','ATS_SUBMISSION','ATS_INTERVIEW'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_c ats.sla_clock%rowtype;
  v_from text;
  v_now timestamptz := now();
  v_corr uuid := gen_random_uuid();
begin
  -- Unlocked, org-scoped read of entity_type (never updated by any command) so the clock-specific privilege is checked
  -- BEFORE the row lock: an unprivileged caller never waits on, or holds, the lock.
  select * into v_c from ats.sla_clock where organization_id = v_org and id = p_clock_id;
  if not found then raise exception 'SLA clock not found.' using errcode = 'P0002'; end if;
  perform ats.fn_guard_79(array[ats.fn_sla_interface_79(v_c.entity_type)], 'UPDATE');
  select * into v_c from ats.sla_clock
   where organization_id = v_org and id = p_clock_id and entity_type = v_c.entity_type for update;
  if not found then raise exception 'SLA clock not found.' using errcode = 'P0002'; end if;
  if p_expected_revision is distinct from v_c.revision then
    raise exception 'SLA clock was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if v_c.completed_at is not null
     or (p_command = 'PAUSE' and v_c.paused_at is not null)
     or (p_command = 'RESUME' and v_c.paused_at is null) then
    raise exception 'SLA clock move not allowed.' using errcode = '55000';
  end if;

  v_from := v_c.state;
  if p_command = 'PAUSE' then
    update ats.sla_clock set paused_at = v_now, state = 'PAUSED', revision = revision + 1
     where organization_id = v_org and id = v_c.id returning * into v_c;
  elsif p_command = 'RESUME' then
    update ats.sla_clock set due_at = due_at + (v_now - paused_at), paused_at = null,
           state = ats.fn_sla_state(starts_at, due_at + (v_now - paused_at), null, null, v_now), revision = revision + 1
     where organization_id = v_org and id = v_c.id returning * into v_c;
  else
    update ats.sla_clock set completed_at = v_now, paused_at = null, state = 'COMPLETED', revision = revision + 1
     where organization_id = v_org and id = v_c.id returning * into v_c;
  end if;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'SLA_CLOCK', v_c.id,
          case p_command when 'PAUSE' then 'SLA_CLOCK_PAUSED' when 'RESUME' then 'SLA_CLOCK_RESUMED' else 'SLA_CLOCK_COMPLETED' end,
          v_uid, v_corr,
          jsonb_build_object('clock_id', v_c.id, 'entity_type', v_c.entity_type, 'entity_id', v_c.entity_id,
                             'from_state', v_from, 'to_state', v_c.state));
  return jsonb_build_object('entity', to_jsonb(v_c), 'revision', v_c.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

create or replace function ats.fn_pause_sla_clock(p_clock_id uuid, p_expected_revision integer)
returns jsonb language sql security definer set search_path = ats, pg_temp as $$
  select ats.fn_sla_command_79(p_clock_id, p_expected_revision, 'PAUSE') $$;
create or replace function ats.fn_resume_sla_clock(p_clock_id uuid, p_expected_revision integer)
returns jsonb language sql security definer set search_path = ats, pg_temp as $$
  select ats.fn_sla_command_79(p_clock_id, p_expected_revision, 'RESUME') $$;
create or replace function ats.fn_complete_sla_clock(p_clock_id uuid, p_expected_revision integer)
returns jsonb language sql security definer set search_path = ats, pg_temp as $$
  select ats.fn_sla_command_79(p_clock_id, p_expected_revision, 'COMPLETE') $$;

-- Read: privilege <interface of p_entity_type>:READ, 1-200 ids, org-filtered; ids not found (or of another
-- organization) are simply absent. `state` is recomputed at read time; `stored_state` is what the last command stored.
create or replace function ats.fn_read_sla_clocks(p_entity_type text, p_ids uuid[])
returns jsonb language plpgsql stable security definer set search_path = ats, pg_temp as $$
declare v_org bigint;
begin
  v_org := ats.fn_guard_79(null, null);
  if p_entity_type is null or ats.fn_sla_interface_79(p_entity_type) is null then
    raise exception 'Unknown SLA entity type.' using errcode = '23514';
  end if;
  perform ats.fn_guard_79(array[ats.fn_sla_interface_79(p_entity_type)], 'READ');
  if p_ids is null or coalesce(cardinality(p_ids), 0) not between 1 and 200 then
    raise exception 'p_ids must hold 1 to 200 ids' using errcode = '23514';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(c) || jsonb_build_object(
                            'stored_state', c.state,
                            'state', ats.fn_sla_state(c.starts_at, c.due_at, c.paused_at, c.completed_at, now())) order by c.entity_id)
                     from ats.sla_clock c
                    where c.organization_id = v_org and c.entity_type = p_entity_type and c.entity_id = any (p_ids)), '[]'::jsonb);
end $$;

do $own$
declare s text;
begin
  foreach s in array array[
    'ats.fn_sla_state(timestamptz,timestamptz,timestamptz,timestamptz,timestamptz)', 'ats.fn_start_sla_clock(text,uuid,timestamptz,timestamptz)',
    'ats.fn_pause_sla_clock(uuid,integer)', 'ats.fn_resume_sla_clock(uuid,integer)', 'ats.fn_complete_sla_clock(uuid,integer)',
    'ats.fn_read_sla_clocks(text,uuid[])'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
  foreach s in array array['ats.fn_sla_interface_79(text)', 'ats.fn_sla_command_79(uuid,integer,text)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon, authenticated', s);
  end loop;
end $own$;

-- audit CHECKs: re-widened only when they are exactly the 96 text
do $chk$
declare
  v_et94 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','SLA_CLOCK','VENDOR_METRIC_POINT',
                         'RTR_AUTHORIZATION','SUBMISSION'];
  v_et96 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','VENDOR_METRIC_POINT',
                         'RTR_AUTHORIZATION','SUBMISSION'];
  v_ac94 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN','INTERVIEW_PANEL_SET'];
  v_ac96 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN','INTERVIEW_PANEL_SET'];
  v_cur_et text; v_cur_ac text;
begin
  select pg_get_constraintdef(oid) into v_cur_et from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  if v_cur_et = pg_temp.ats96_check_text('entity_type', v_et96) then
    alter table ats.audit_event drop constraint audit_event_entity_type_check;
    execute format('alter table ats.audit_event add constraint audit_event_entity_type_check check (entity_type = any (%s))', pg_temp.ats96_array_sql(v_et94));
  end if;
  if v_cur_ac = pg_temp.ats96_check_text('action', v_ac96) then
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))', pg_temp.ats96_array_sql(v_ac94));
  end if;
end $chk$;

commit;
