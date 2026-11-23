-- Druthion ATS organization RTR policy (schema `ats`). Follows 101. PROPOSED: NOT applied to any project. Apply only with the owner's separate approval, never with `supabase db push`.
--
-- WHY. Until the candidate portal exists nobody can sign a right-to-represent (RTR) in the system, yet fn_transition_stage (-> RTR_DONE) and fn_prepare_submission refuse without one.
--   Owner decision 2026-11-17: for the internal phase an authorized recruiter may prepare a submission with no RTR, and the requirement must stay switchable per organization.
--
-- WHAT.
--   ats.org_setting(organization_id, rtr_required default FALSE): one row per organization that has changed it. NO ROW = NOT required (the internal-phase default; this is a behaviour
--     change for every organization the moment 102 is applied: today every organization is enforced). Set it to TRUE and the old behaviour returns exactly.
--   ats.org_setting_event: append-only history of every change (who, when, old, new).
--   ats.fn_set_rtr_policy(boolean): ATS_SETUP UPDATE only; idempotent; writes the setting and one event row.
--   ats.fn_rtr_required(org): internal helper (no client can execute it).
--   fn_transition_stage: the RTR_DONE check runs only when the policy requires an RTR.
--   fn_prepare_submission: with the policy OFF it links a valid RTR if one exists, else the submission has rtr_authorization_id NULL and its snapshot says "rtr": null.
--     An unsigned, expired or revoked RTR is NEVER treated as approved: the link is made only to a signed, unrevoked, unexpired authorization, in either mode.
--   Unchanged: fn_sign_rtr, fn_revoke_rtr (92), the send guard (99: a revoked RTR still blocks a send), every audit and history row.
-- Both command edits are asserted text edits of the live bodies (each needle must occur exactly the stated number of times, else nothing changes).
begin;

-- one or two needle/replacement pairs, all applied BEFORE the function is recreated (a half-applied pair would not compile)
create function pg_temp.ats102_patch(p_sig text, p_old text, p_new text, p_old2 text default null, p_new2 text default null) returns void language plpgsql as $$
declare v_def text; v_n integer;
begin
  v_def := pg_get_functiondef(p_sig::regprocedure);
  v_n := (length(v_def) - length(replace(v_def, p_old, ''))) / length(p_old);
  if v_n <> 1 then raise exception 'ATS102_PRECONDITION: % has % occurrence(s) of the text to change, expected 1. Nothing was changed.', p_sig, v_n using errcode = '55000'; end if;
  v_def := replace(v_def, p_old, p_new);
  if p_old2 is not null then
    v_n := (length(v_def) - length(replace(v_def, p_old2, ''))) / length(p_old2);
    if v_n <> 1 then raise exception 'ATS102_PRECONDITION: % has % occurrence(s) of the second text to change, expected 1. Nothing was changed.', p_sig, v_n using errcode = '55000'; end if;
    v_def := replace(v_def, p_old2, p_new2);
  end if;
  execute v_def;
end $$;

do $pre$
begin
  if to_regclass('ats.rtr_authorization') is null or to_regclass('ats.submission') is null or to_regprocedure('ats.fn_guard_79(text[],text)') is null
     or to_regprocedure('ats.fn_transition_stage(uuid,integer,text,text)') is null or to_regprocedure('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)') is null then
    raise exception 'ATS102_PRECONDITION: an ats table or command is missing (apply 73-99 first). Nothing was changed.' using errcode = '55000';
  end if;
  if to_regclass('ats.org_setting') is not null then
    raise exception 'ATS102_PRECONDITION: ats.org_setting already exists (102 is already applied). Nothing was changed.' using errcode = '55000';
  end if;
end $pre$;

create table ats.org_setting (
  organization_id bigint primary key references admin.organization(organization_id),
  rtr_required boolean not null default false,
  revision integer not null default 1,
  updated_by uuid,
  updated_at timestamptz not null default now()
);
create table ats.org_setting_event (
  id bigint generated always as identity primary key,
  organization_id bigint not null references admin.organization(organization_id),
  setting text not null check (setting in ('RTR_REQUIRED')),
  old_value text,
  new_value text not null,
  changed_by uuid,
  changed_at timestamptz not null default now()
);
create index org_setting_event_org_idx on ats.org_setting_event (organization_id, changed_at desc);

do $rls$
declare r record;
begin
  for r in select * from (values ('org_setting', array['ATS_SETUP','ATS_SUBMISSION','ATS_PIPELINE','ATS_DASHBOARD']), ('org_setting_event', array['ATS_SETUP'])) x(tbl, codes) loop
    execute format('alter table ats.%I enable row level security', r.tbl);
    execute format('alter table ats.%I force row level security', r.tbl);
    execute format('revoke all on ats.%I from public, anon, authenticated', r.tbl);
    execute format('grant select on ats.%I to authenticated', r.tbl);
    execute format('grant all on ats.%I to service_role', r.tbl);
    execute format('create policy active_organization_only on ats.%I as restrictive for all to authenticated using (organization_id = (select admin.fn_caller_organization_id())) with check (organization_id = (select admin.fn_caller_organization_id()))', r.tbl);
    execute format('create policy must_change_password_guard on ats.%I as restrictive for all to authenticated using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true)', r.tbl);
    execute format('create policy %I on ats.%I for select to authenticated using ((select ats.fn_can(%L::text[], ''READ'')))', r.tbl || '_read', r.tbl, r.codes);
  end loop;
end $rls$;
grant usage on sequence ats.org_setting_event_id_seq to service_role;

create function ats.fn_rtr_required(p_org bigint) returns boolean language sql stable security definer set search_path = ats, pg_temp as $$
  select coalesce((select s.rtr_required from ats.org_setting s where s.organization_id = p_org), false)
$$;
alter function ats.fn_rtr_required(bigint) owner to postgres;
revoke all on function ats.fn_rtr_required(bigint) from public, anon, authenticated;

create function ats.fn_set_rtr_policy(p_required boolean)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_SETUP'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_old boolean;
  v_row ats.org_setting%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  if p_required is null then raise exception 'A true or false value is required.' using errcode = '23514'; end if;
  select * into v_row from ats.org_setting where organization_id = v_org for update;
  v_old := coalesce(v_row.rtr_required, false);
  if found and v_old = p_required then
    return jsonb_build_object('entity', to_jsonb(v_row), 'revision', v_row.revision, 'correlation_id', v_corr, 'replayed', true);
  end if;
  if not found and p_required = false then
    -- the default already says "not required": record nothing, return the effective value
    return jsonb_build_object('entity', jsonb_build_object('organization_id', v_org, 'rtr_required', false), 'revision', 0, 'correlation_id', v_corr, 'replayed', true);
  end if;
  insert into ats.org_setting (organization_id, rtr_required, updated_by) values (v_org, p_required, v_uid)
  on conflict (organization_id) do update set rtr_required = excluded.rtr_required, revision = ats.org_setting.revision + 1, updated_by = v_uid, updated_at = now()
  returning * into v_row;
  insert into ats.org_setting_event (organization_id, setting, old_value, new_value, changed_by) values (v_org, 'RTR_REQUIRED', v_old::text, p_required::text, v_uid);
  return jsonb_build_object('entity', to_jsonb(v_row), 'revision', v_row.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;
alter function ats.fn_set_rtr_policy(boolean) owner to postgres;
revoke all on function ats.fn_set_rtr_policy(boolean) from public, anon;
grant execute on function ats.fn_set_rtr_policy(boolean) to authenticated;

-- the two commands ---------------------------------------------------------------------------------------------
select pg_temp.ats102_patch('ats.fn_transition_stage(uuid,integer,text,text)',
  'if p_to_stage = ''RTR_DONE'' and not exists (',
  'if p_to_stage = ''RTR_DONE'' and ats.fn_rtr_required(v_org) and not exists (');
select pg_temp.ats102_patch('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)',
  'if not found then raise exception ''A valid right-to-represent authorization is required.'' using errcode = ''55000''; end if;',
  'if not found and ats.fn_rtr_required(v_org) then raise exception ''A valid right-to-represent authorization is required.'' using errcode = ''55000''; end if;');
select pg_temp.ats102_patch('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)',
  '''rtr'', jsonb_build_object(''id'', v_rtr.id,',
  '''rtr'', case when v_rtr.id is null then null else jsonb_build_object(''id'', v_rtr.id,',
  '''signature_method'', v_rtr.signature_method, ''evidence_sha256'', v_rtr.evidence_sha256),',
  '''signature_method'', v_rtr.signature_method, ''evidence_sha256'', v_rtr.evidence_sha256) end,');

comment on table ats.org_setting is 'ATS per-organization settings. rtr_required: absent row = FALSE (internal phase). Written only by ats.fn_set_rtr_policy.';
commit;
notify pgrst, 'reload schema';
