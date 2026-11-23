-- 20261103220000 — Offer lifecycle for Talent Acquisition (WFO_ATS_OFFER).
--
-- Problem: wfo.fn_ats_decide_offer (20261002022033) can never succeed: the 20261002024139 guard refuses any change to
-- approved_* / decision_note / APPROVED-REJECTED status, including its own UPDATE, so 20261005120000 revoked it. With
-- status also revoked from authenticated at column level, no offer can leave DRAFT at all. Two gaps besides:
-- an offer could be INSERTed already APPROVED (the guard is UPDATE-only), and an offer's terms could be edited after
-- approval.
--
-- Fix:
--  1. wfo.fn_ats_offer_transition(p_offer_id, p_action, p_reason) -- SECURITY DEFINER, the only way an offer's status
--     changes. It raises a transaction-local flag (wfo.ats_offer_decision) that the guard honours, so the guard keeps
--     refusing every direct client write. Moves:
--       SUBMIT   DRAFT              -> PENDING_APPROVAL   WFO_ATS_OFFER UPDATE
--       APPROVE  PENDING_APPROVAL   -> APPROVED           WFO_ATS_OFFER APPROVE (stamps approved_at/by)
--       REJECT   PENDING_APPROVAL   -> REJECTED           WFO_ATS_OFFER APPROVE, reason required
--       SEND     APPROVED           -> SENT               WFO_ATS_OFFER UPDATE
--       ACCEPT   SENT               -> ACCEPTED           WFO_ATS_OFFER UPDATE; the application becomes HIRED
--       DECLINE  SENT               -> DECLINED           WFO_ATS_OFFER UPDATE, reason recorded
--       WITHDRAW DRAFT/PENDING/APPROVED/SENT -> WITHDRAWN WFO_ATS_OFFER UPDATE, reason required
--       REVISE   REJECTED/DECLINED/WITHDRAWN -> DRAFT     WFO_ATS_OFFER UPDATE, clears the approval
--  2. fn_ats_guard_immutable_fields additionally refuses changes to an offer's terms unless it is DRAFT, and lets the
--     approval fields change only while the transition flag is set. Its other checks are unchanged.
--  3. An INSERT guard on wfo_ats_offer forces new offers to DRAFT with no approval fields.
-- The old fn_ats_decide_offer stays revoked and untouched.
-- Rollback: rollbacks/20261103220000_..._rollback.sql.

begin;

do $pre$
declare v_def text;
begin
  if to_regclass('wfo.wfo_ats_offer') is null or to_regclass('wfo.wfo_ats_application') is null then
    raise exception 'ATS tables are missing. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_ats_offer_transition(uuid,text,text)') is not null then
    raise exception 'wfo.fn_ats_offer_transition already exists. Nothing was changed.';
  end if;
  v_def := pg_get_functiondef('wfo.fn_ats_guard_immutable_fields()'::regprocedure);
  if v_def not ilike '%Approval fields can only be changed through the protected decision action%'
     or v_def not ilike '%Record provenance cannot be changed%' then
    raise exception 'fn_ats_guard_immutable_fields has drifted from the 20261002024139 body. Nothing was changed.';
  end if;
end $pre$;

-- ── 2. Guard: same checks as 20261002024139, plus the transition flag and DRAFT-only terms ─────────────
create or replace function wfo.fn_ats_guard_immutable_fields()
returns trigger
language plpgsql
set search_path = pg_catalog
as $$
declare
  v_deciding boolean := coalesce(current_setting('wfo.ats_offer_decision', true), '') = 'on';
begin
  if new.organization_id is distinct from old.organization_id then
    raise exception using errcode='42501', message='Organization ownership cannot be changed.';
  end if;
  if new.created_by is distinct from old.created_by or new.created_at is distinct from old.created_at then
    raise exception using errcode='42501', message='Record provenance cannot be changed.';
  end if;
  new.updated_by := auth.uid();
  if tg_table_name = 'wfo_ats_opening' and (
    new.approved_at is distinct from old.approved_at or
    new.approved_by is distinct from old.approved_by or
    new.decision_note is distinct from old.decision_note
  ) then
    raise exception using errcode='42501', message='Approval fields can only be changed through the protected decision action.';
  end if;
  if tg_table_name = 'wfo_ats_offer' then
    if not v_deciding and (
      new.approved_at is distinct from old.approved_at or
      new.approved_by is distinct from old.approved_by or
      new.decision_note is distinct from old.decision_note or
      new.status is distinct from old.status
    ) then
      raise exception using errcode='42501', message='Approval fields can only be changed through the protected decision action.';
    end if;
    if old.status <> 'DRAFT' and (
      new.currency_code is distinct from old.currency_code or new.base_salary is distinct from old.base_salary or
      new.bonus_amount is distinct from old.bonus_amount or new.equity_summary is distinct from old.equity_summary or
      new.start_date is distinct from old.start_date or new.expires_at is distinct from old.expires_at or
      new.application_id is distinct from old.application_id
    ) then
      raise exception using errcode='42501', message='Offer terms can only be changed while the offer is a draft. Revise it first.';
    end if;
  end if;
  return new;
end;
$$;
revoke execute on function wfo.fn_ats_guard_immutable_fields() from public, anon, authenticated;

-- ── 3. New offers start as drafts ─────────────────────────────────────────────────────────────
create or replace function wfo.fn_ats_offer_insert_guard()
returns trigger
language plpgsql
set search_path = pg_catalog
as $$
begin
  new.status := 'DRAFT';
  new.approved_at := null;
  new.approved_by := null;
  new.decision_note := null;
  return new;
end;
$$;
revoke execute on function wfo.fn_ats_offer_insert_guard() from public, anon, authenticated;
create trigger wfo_ats_offer_insert_guard before insert on wfo.wfo_ats_offer
  for each row execute function wfo.fn_ats_offer_insert_guard();

-- ── 1. The transition ─────────────────────────────────────────────────────────────────────────
create or replace function wfo.fn_ats_offer_transition(p_offer_id uuid, p_action text, p_reason text default null)
returns wfo.wfo_ats_offer
language plpgsql
security definer
set search_path = pg_catalog, wfo, admin
as $$
declare
  v_offer wfo.wfo_ats_offer;
  v_org bigint := admin.fn_caller_organization_id();
  v_action text := upper(btrim(coalesce(p_action, '')));
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_to text;
  v_from text[];
  v_priv text := 'UPDATE';
begin
  if (select admin.fn_session_must_change_password()) is true then
    raise exception using errcode='42501', message='You must change your temporary password before using this service.';
  end if;
  if auth.uid() is null then raise exception using errcode='28000', message='No signed-in application user.'; end if;
  if v_org is null then raise exception using errcode='42501', message='No active organization.'; end if;

  case v_action
    when 'SUBMIT'   then v_from := array['DRAFT'];                                       v_to := 'PENDING_APPROVAL';
    when 'APPROVE'  then v_from := array['PENDING_APPROVAL'];                            v_to := 'APPROVED';  v_priv := 'APPROVE';
    when 'REJECT'   then v_from := array['PENDING_APPROVAL'];                            v_to := 'REJECTED';  v_priv := 'APPROVE';
    when 'SEND'     then v_from := array['APPROVED'];                                    v_to := 'SENT';
    when 'ACCEPT'   then v_from := array['SENT'];                                        v_to := 'ACCEPTED';
    when 'DECLINE'  then v_from := array['SENT'];                                        v_to := 'DECLINED';
    when 'WITHDRAW' then v_from := array['DRAFT','PENDING_APPROVAL','APPROVED','SENT']; v_to := 'WITHDRAWN';
    when 'REVISE'   then v_from := array['REJECTED','DECLINED','WITHDRAWN'];            v_to := 'DRAFT';
    else raise exception using errcode='22023', message='Unknown offer action.';
  end case;

  select * into v_offer from wfo.wfo_ats_offer where offer_id = p_offer_id and organization_id = v_org for update;
  if not found then raise exception using errcode='P0002', message='Offer not found in the active organization.'; end if;

  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_ATS_OFFER'], v_priv) then
    raise exception using errcode='42501', message = case when v_priv = 'APPROVE'
      then 'You do not have permission to approve or reject offers.' else 'You do not have permission to change offers.' end;
  end if;
  if not (v_offer.status = any(v_from)) then
    raise exception using errcode='23514', message = format('A %s offer cannot be %s.', lower(replace(v_offer.status, '_', ' ')),
      case v_action when 'SUBMIT' then 'sent for approval' when 'APPROVE' then 'approved' when 'REJECT' then 'rejected'
        when 'SEND' then 'sent' when 'ACCEPT' then 'marked accepted' when 'DECLINE' then 'marked declined'
        when 'WITHDRAW' then 'withdrawn' else 'revised' end);
  end if;
  if v_action in ('REJECT','WITHDRAW') and v_reason is null then
    raise exception using errcode='23514', message='A reason is required.';
  end if;
  if v_action = 'ACCEPT' and exists (select 1 from wfo.wfo_ats_application where application_id = v_offer.application_id and status in ('REJECTED','WITHDRAWN')) then
    raise exception using errcode='23514', message='The application is closed. Reopen it before accepting the offer.';
  end if;

  perform set_config('wfo.ats_offer_decision', 'on', true);
  update wfo.wfo_ats_offer set
    status = v_to,
    approved_at = case when v_action = 'APPROVE' then now() when v_action in ('REJECT','REVISE') then null else approved_at end,
    approved_by = case when v_action in ('APPROVE','REJECT') then auth.uid() when v_action = 'REVISE' then null else approved_by end,
    decision_note = case when v_action in ('APPROVE','REJECT','DECLINE','WITHDRAW') then v_reason when v_action = 'REVISE' then null else decision_note end,
    updated_at = now()
  where offer_id = p_offer_id
  returning * into v_offer;
  perform set_config('wfo.ats_offer_decision', 'off', true);

  if v_action = 'ACCEPT' then
    update wfo.wfo_ats_application set current_stage = 'HIRED', status = 'HIRED', updated_at = now()
     where application_id = v_offer.application_id and organization_id = v_org;
  end if;
  return v_offer;
end;
$$;
revoke all on function wfo.fn_ats_offer_transition(uuid, text, text) from public, anon;
grant execute on function wfo.fn_ats_offer_transition(uuid, text, text) to authenticated, service_role;

-- ── Postcheck ────────────────────────────────────────────────────────────────────────────────
do $post$
begin
  if not has_function_privilege('authenticated', 'wfo.fn_ats_offer_transition(uuid,text,text)', 'EXECUTE') then
    raise exception 'Postcheck failed: authenticated cannot execute fn_ats_offer_transition.';
  end if;
  if has_function_privilege('anon', 'wfo.fn_ats_offer_transition(uuid,text,text)', 'EXECUTE') then
    raise exception 'Postcheck failed: anon can execute fn_ats_offer_transition.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_ats_decide_offer(uuid,text,text)', 'EXECUTE') then
    raise exception 'Postcheck failed: the old fn_ats_decide_offer became executable.';
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'wfo_ats_offer_insert_guard' and tgrelid = 'wfo.wfo_ats_offer'::regclass) then
    raise exception 'Postcheck failed: offer insert guard missing.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;
