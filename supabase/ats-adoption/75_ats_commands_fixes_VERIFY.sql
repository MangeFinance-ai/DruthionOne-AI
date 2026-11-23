-- READ-ONLY assertions for 75_ats_commands_fixes_PROPOSED.sql. Raises on the first failure.
-- audit_event policies are checked on audit_event alone (no comparison with another table): exactly three, each
-- compared by name to the exact expected flag (permissive/restrictive), command, roles ({authenticated} exactly)
-- and exact pg_get_expr text of USING and WITH CHECK. Expected text captured from a scratch Postgres 17 DB with
-- 75 applied. pg_get_expr text is stable within a Postgres major version; if live shows different (but equivalent)
-- text, the owner should re-capture it there and update the strings below.
do $$
declare
  a record;
  t int2;
begin
  if (select count(*) from pg_catalog.pg_policy where polrelid = 'ats.audit_event'::regclass) <> 3 then
    raise exception 'audit_event must have exactly 3 policies';
  end if;
  for a in
    select e.polname, e.perm, e.cmd, e.q, e.w, p.polname is not null as present, p.polpermissive, p.polcmd,
           p.polroles::regrole[]::text[] roles, pg_get_expr(p.polqual, p.polrelid) gq, pg_get_expr(p.polwithcheck, p.polrelid) gw
      from (values
        ('active_organization_only', false, '*',
         '(organization_id = ( SELECT admin.fn_caller_organization_id() AS fn_caller_organization_id))',
         '(organization_id = ( SELECT admin.fn_caller_organization_id() AS fn_caller_organization_id))'),
        ('must_change_password_guard', false, '*',
         '(( SELECT admin.fn_session_must_change_password() AS fn_session_must_change_password) IS NOT TRUE)',
         '(( SELECT admin.fn_session_must_change_password() AS fn_session_must_change_password) IS NOT TRUE)'),
        ('audit_event_read', true, 'r',
         '( SELECT ats.fn_can(''{ATS_REPORT}''::text[], ''READ''::text) AS fn_can)',
         null)) e(polname, perm, cmd, q, w)
      left join pg_catalog.pg_policy p on p.polrelid = 'ats.audit_event'::regclass and p.polname = e.polname
  loop
    if not a.present then raise exception 'audit_event.% missing', a.polname; end if;
    if a.polpermissive <> a.perm then raise exception 'audit_event.% permissive=% (want %)', a.polname, a.polpermissive, a.perm; end if;
    if a.polcmd::text <> a.cmd then raise exception 'audit_event.% command % (want %)', a.polname, a.polcmd, a.cmd; end if;
    if a.roles is distinct from array['authenticated'] then raise exception 'audit_event.% roles % (want {authenticated})', a.polname, a.roles; end if;
    if a.gq is distinct from a.q then raise exception 'audit_event.% USING % (want %)', a.polname, a.gq, a.q; end if;
    if a.gw is distinct from a.w then raise exception 'audit_event.% WITH CHECK % (want %)', a.polname, a.gw, a.w; end if;
  end loop;

  -- scorecard trigger: BEFORE, ROW, UPDATE and DELETE (tgtype bits 1 row, 2 before, 8 delete, 16 update)
  select tgtype into t from pg_catalog.pg_trigger
   where tgname = 'interview_scorecard_immutable_after_submit' and tgrelid = 'ats.interview_scorecard'::regclass;
  if t is null or (t & 1) = 0 or (t & 2) = 0 or (t & 8) = 0 or (t & 16) = 0 then
    raise exception 'scorecard trigger must be BEFORE UPDATE OR DELETE FOR EACH ROW, tgtype=%', t;
  end if;

  if pg_get_functiondef('ats.fn_decide_offer(uuid,integer,text)'::regprocedure) !~ 'ATS_OFFER_CREATOR_UNKNOWN' then
    raise exception 'fn_decide_offer lacks the null-creator refusal';
  end if;
  if pg_get_functiondef('ats.fn_create_offer(uuid,integer,text,numeric,numeric,text,text,date,date)'::regprocedure) !~ 'ATS_OFFER_ALREADY_ACCEPTED' then
    raise exception 'fn_create_offer lacks the accepted-offer refusal';
  end if;
  if pg_get_functiondef('ats.fn_create_offer(uuid,integer,text,numeric,numeric,text,text,date,date)'::regprocedure) !~ 'ATS_OFFER_LIVE_EXISTS' then
    raise exception 'fn_create_offer lacks the live-offer refusal';
  end if;
  if pg_get_functiondef('ats.fn_complete_interview(uuid,integer,text)'::regprocedure) !~ 'v_app\.status <> ''ACTIVE''' then
    raise exception 'fn_complete_interview lacks the ACTIVE application check';
  end if;
end $$;

select 'ats_commands_fixes verify OK' as result;
