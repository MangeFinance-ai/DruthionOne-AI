-- Rollback of 102_ats_rtr_policy_PROPOSED.sql. Scratch / owner-approved use only.
-- Restores the two command bodies (RTR enforced for everyone again, as before 102), drops the policy functions, the setting and its history (a NOTICE gives the counts).
-- Submissions prepared without an RTR stay as they are (rtr_authorization_id NULL is valid in the core schema); nothing in ats.submission, stage_history or audit_event is touched.
begin;

create function pg_temp.ats102_unpatch(p_sig text, p_new text, p_old text, p_new2 text default null, p_old2 text default null) returns void language plpgsql as $$
declare v_def text; v_n integer;
begin
  v_def := pg_get_functiondef(p_sig::regprocedure);
  v_n := (length(v_def) - length(replace(v_def, p_new, ''))) / length(p_new);
  if v_n <> 1 then raise exception 'ATS102_ROLLBACK_BLOCKED: % has % occurrence(s) of the 102 text, expected 1. Nothing was changed.', p_sig, v_n using errcode = '55000'; end if;
  v_def := replace(v_def, p_new, p_old);
  if p_new2 is not null then
    v_n := (length(v_def) - length(replace(v_def, p_new2, ''))) / length(p_new2);
    if v_n <> 1 then raise exception 'ATS102_ROLLBACK_BLOCKED: % has % occurrence(s) of the second 102 text, expected 1. Nothing was changed.', p_sig, v_n using errcode = '55000'; end if;
    v_def := replace(v_def, p_new2, p_old2);
  end if;
  execute v_def;
end $$;

do $guard$
declare n_set integer; n_ev integer;
begin
  if to_regclass('ats.org_setting') is null then raise exception 'ATS102_ROLLBACK_BLOCKED: 102 is not applied. Nothing was changed.' using errcode = '55000'; end if;
  select count(*) into n_set from ats.org_setting; select count(*) into n_ev from ats.org_setting_event;
  raise notice '102 rollback drops % setting row(s) and % history row(s).', n_set, n_ev;
end $guard$;

select pg_temp.ats102_unpatch('ats.fn_transition_stage(uuid,integer,text,text)',
  'if p_to_stage = ''RTR_DONE'' and ats.fn_rtr_required(v_org) and not exists (', 'if p_to_stage = ''RTR_DONE'' and not exists (');
select pg_temp.ats102_unpatch('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)',
  'if not found and ats.fn_rtr_required(v_org) then raise exception ''A valid right-to-represent authorization is required.'' using errcode = ''55000''; end if;',
  'if not found then raise exception ''A valid right-to-represent authorization is required.'' using errcode = ''55000''; end if;');
select pg_temp.ats102_unpatch('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)',
  '''rtr'', case when v_rtr.id is null then null else jsonb_build_object(''id'', v_rtr.id,', '''rtr'', jsonb_build_object(''id'', v_rtr.id,',
  '''signature_method'', v_rtr.signature_method, ''evidence_sha256'', v_rtr.evidence_sha256) end,', '''signature_method'', v_rtr.signature_method, ''evidence_sha256'', v_rtr.evidence_sha256),');

drop function ats.fn_set_rtr_policy(boolean);
drop function ats.fn_rtr_required(bigint);
drop table ats.org_setting_event;
drop table ats.org_setting;
commit;
notify pgrst, 'reload schema';
