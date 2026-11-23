-- Druthion ATS submission message fields + 180-day duplicate check (schema `ats`). Follows 97. APPLIED live 2026-11-16 (project ftvphmlllttgtpmmgzvp).
-- 98a: ats.submission gets cc_emails (max 5), subject (max 200), cover_letter (max 8000), set by fn_set_submission_message
--      (ATS_SUBMISSION UPDATE; only while DRAFT or READY; frozen once sent). Never in the audit row (ids + flag only).
--      The three non-rate columns join the readable column list. Email SENDING (outbox + worker) is NOT here: provider pending.
-- 98c: fn_check_submission_duplicates(application, vendor): read-only advisory. Same CANDIDATE only; same_vendor and
--      same_client use sent_at within 180 days; same_requisition = another application of the same candidate whose opening
--      shares the same non-empty vendor_requisition_ref (no window). Returns no rate, payload or recipient.
begin;

create function pg_temp.ats98_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats98_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $pre$
declare
  v_ac97 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN','INTERVIEW_PANEL_SET',
                         'HANDOFF_AUTHORIZED','HANDOFF_RECORDED'];
  v_ac98 text[] := array['SUBMISSION_MESSAGE_SET'];
  v_cur_ac text;
begin
  if to_regclass('ats.submission') is null or to_regclass('ats.candidate_application') is null or to_regclass('ats.job_opening') is null
     or to_regclass('mfin.vendor') is null or to_regprocedure('ats.fn_guard_79(text[],text)') is null then
    raise exception 'ATS98_PRECONDITION: ats.submission, candidate_application, job_opening, mfin.vendor or fn_guard_79 is missing. Nothing was changed.' using errcode = '55000';
  end if;
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  if v_cur_ac is distinct from pg_temp.ats98_check_text('action', v_ac97) and v_cur_ac is distinct from pg_temp.ats98_check_text('action', v_ac97 || v_ac98) then
    raise exception 'ATS98_PRECONDITION: audit_event_action_check is neither the 97 nor the 98 definition (apply 97 first). Nothing was changed.' using errcode = '55000';
  end if;
  if v_cur_ac = pg_temp.ats98_check_text('action', v_ac97) then
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))', pg_temp.ats98_array_sql(v_ac97 || v_ac98));
  end if;
end $pre$;

alter table ats.submission add column if not exists cc_emails text[] not null default '{}';
alter table ats.submission add column if not exists subject text;
alter table ats.submission add column if not exists cover_letter text;
do $con$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'ats.submission'::regclass and conname = 'submission_cc_emails_count_check') then
    alter table ats.submission add constraint submission_cc_emails_count_check check (cardinality(cc_emails) <= 5);
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'ats.submission'::regclass and conname = 'submission_subject_length_check') then
    alter table ats.submission add constraint submission_subject_length_check check (char_length(subject) <= 200);
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'ats.submission'::regclass and conname = 'submission_cover_letter_length_check') then
    alter table ats.submission add constraint submission_cover_letter_length_check check (char_length(cover_letter) <= 8000);
  end if;
end $con$;
grant select (cc_emails, subject, cover_letter) on ats.submission to authenticated;

create or replace function ats.fn_set_submission_message(p_submission_id uuid, p_expected_revision integer, p_cc text[], p_subject text, p_cover_letter text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_SUBMISSION'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_sub ats.submission%rowtype;
  v_cc text[];
  v_subject text := nullif(btrim(coalesce(p_subject, '')), '');
  v_cover text := nullif(btrim(coalesce(p_cover_letter, '')), '');
  v_corr uuid := gen_random_uuid();
begin
  select * into v_sub from ats.submission where organization_id = v_org and id = p_submission_id for update;
  if not found then raise exception 'Submission not found.' using errcode = 'P0002'; end if;
  if p_expected_revision is distinct from v_sub.revision then
    raise exception 'Submission was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if p_cc is null or exists (select 1 from unnest(p_cc) u(x) where x is null) then
    raise exception 'CC must be a list of email addresses (it may be empty).' using errcode = '23514';
  end if;
  select coalesce(array_agg(distinct lower(btrim(x)) order by lower(btrim(x))), '{}') into v_cc from unnest(p_cc) u(x);
  if cardinality(v_cc) > 5 then raise exception 'At most 5 CC addresses.' using errcode = '23514'; end if;
  if exists (select 1 from unnest(v_cc) u(x) where x !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or char_length(x) > 254) then
    raise exception 'A CC address is not a valid email address.' using errcode = '23514';
  end if;
  if v_subject is not null and char_length(v_subject) > 200 then raise exception 'The subject can be at most 200 characters.' using errcode = '23514'; end if;
  if v_cover is not null and char_length(v_cover) > 8000 then raise exception 'The cover letter can be at most 8000 characters.' using errcode = '23514'; end if;
  if v_sub.status not in ('DRAFT','READY') then
    raise exception 'The message can only be changed before the submission is sent.' using errcode = '55000';
  end if;

  if v_sub.cc_emails = v_cc and v_sub.subject is not distinct from v_subject and v_sub.cover_letter is not distinct from v_cover then
    return jsonb_build_object('entity', to_jsonb(v_sub) - 'bill_rate' - 'pay_rate', 'revision', v_sub.revision, 'correlation_id', v_corr, 'replayed', true);
  end if;
  update ats.submission set cc_emails = v_cc, subject = v_subject, cover_letter = v_cover, revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_sub.id
  returning * into v_sub;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'SUBMISSION', v_sub.id, 'SUBMISSION_MESSAGE_SET', v_uid, v_corr,
          jsonb_build_object('submission_id', v_sub.id, 'application_id', v_sub.application_id, 'message_changed', true));
  return jsonb_build_object('entity', to_jsonb(v_sub) - 'bill_rate' - 'pay_rate', 'revision', v_sub.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

create or replace function ats.fn_check_submission_duplicates(p_application_id uuid, p_vendor_id uuid)
returns jsonb language plpgsql stable security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_SUBMISSION'], 'READ');
  v_app ats.candidate_application%rowtype;
  v_op ats.job_opening%rowtype;
  v_vendor jsonb; v_client jsonb; v_req jsonb;
begin
  select * into v_app from ats.candidate_application where organization_id = v_org and id = p_application_id;
  if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;
  select * into v_op from ats.job_opening where organization_id = v_org and id = v_app.opening_id;

  with m as (
    select s.submission_number, s.sent_at, s.status, s.vendor_id, o2.opening_code, o2.client_name, o2.vendor_requisition_ref, o2.vendor_id as op_vendor_id
      from ats.submission s
      join ats.candidate_application a2 on a2.organization_id = s.organization_id and a2.id = s.application_id
      join ats.job_opening o2 on o2.organization_id = a2.organization_id and o2.id = a2.opening_id
     where s.organization_id = v_org and a2.candidate_id = v_app.candidate_id and s.application_id <> v_app.id)
  select
    coalesce((select jsonb_agg(jsonb_build_object('submission_number', x.submission_number, 'sent_at', x.sent_at, 'status', x.status,
               'vendor_name', (select v.vendor_name from mfin.vendor v where v.organization_id = v_org and v.id::text = x.vendor_id::text), 'opening_code', x.opening_code) order by x.sent_at desc)
              from (select * from m where p_vendor_id is not null and vendor_id = p_vendor_id and sent_at >= now() - interval '180 days' order by sent_at desc limit 20) x), '[]'::jsonb),
    coalesce((select jsonb_agg(jsonb_build_object('submission_number', x.submission_number, 'sent_at', x.sent_at, 'status', x.status,
               'vendor_name', (select v.vendor_name from mfin.vendor v where v.organization_id = v_org and v.id::text = x.vendor_id::text), 'opening_code', x.opening_code) order by x.sent_at desc)
              from (select * from m where lower(btrim(client_name)) = lower(btrim(v_op.client_name)) and sent_at >= now() - interval '180 days' order by sent_at desc limit 20) x), '[]'::jsonb),
    coalesce((select jsonb_agg(jsonb_build_object('submission_number', x.submission_number, 'sent_at', x.sent_at, 'status', x.status,
               'vendor_name', (select v.vendor_name from mfin.vendor v where v.organization_id = v_org and v.id::text = x.vendor_id::text), 'opening_code', x.opening_code) order by x.sent_at desc nulls last)
              from (select * from m where nullif(btrim(coalesce(v_op.vendor_requisition_ref, '')), '') is not null
                                       and btrim(vendor_requisition_ref) = btrim(v_op.vendor_requisition_ref) order by sent_at desc nulls last limit 20) x), '[]'::jsonb)
  into v_vendor, v_client, v_req;
  return jsonb_build_object('window_days', 180, 'same_vendor', v_vendor, 'same_client', v_client, 'same_requisition', v_req);
end $$;

do $own$
declare s text;
begin
  foreach s in array array['ats.fn_set_submission_message(uuid,integer,text[],text,text)', 'ats.fn_check_submission_duplicates(uuid,uuid)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
end $own$;

commit;
