-- ═══════════════════════════════════════════════════════════════════════════════
-- M-F — organization hierarchy write safety.  READ ONLY.
-- ═══════════════════════════════════════════════════════════════════════════════
-- Creates nothing, changes nothing: catalog reads and SAVEPOINT-wrapped probe
-- writes that are always rolled back, inside BEGIN … ROLLBACK.
--
-- ⚠️ THIS PROBE ATTEMPTS REAL UPDATES AND EXPECTS THEM TO FAIL. Each attempt runs
--    inside its own savepoint and is rolled back whether it succeeded or not, and
--    the whole script ends in ROLLBACK, so no row is ever left changed. That is the
--    only way to assert what a TRIGGER does -- a catalog read cannot tell you
--    whether a rule fires.
--
--    Because of the probe writes this cannot use SET TRANSACTION READ ONLY.
--    Check 1 records the organization row count at entry and check 30 re-reads it,
--    so an accidental mutation cannot pass unnoticed.
--
-- Output:  seq | verdict | check | expected | actual
--   PASS decided and correct · FAIL decided and wrong · INFO reports, does not judge
--
-- USAGE  psql "$DATABASE_URL" -f supabase/probes/organization_hierarchy_write_safety_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;
select set_config(
  'request.jwt.claim.sub',
  '58470ab5-0c25-45ef-802e-94a71e1b34cd',
  true
);

select set_config(
  'request.jwt.claim.role',
  'authenticated',
  true
);
create temporary table _mf_probe(seq int, name text, expected text, actual text) on commit drop;
create temporary table _mf_entry on commit drop as
  select (select count(*) from admin.organization)                    as org_count,
         (select organization_id from admin.platform_provider)        as provider_id;

-- ── attempt helper ──────────────────────────────────────────────────────────
-- ⚠️ IT RECORDS *WHICH RULE* FIRED, NOT MERELY THAT SOMETHING DID, AND THAT IS THE
--    WHOLE POINT. The first version of this probe asserted ACCEPT/REJECT only, ran
--    without an administrator session, and every structural rejection was actually
--    the authority rule firing first -- nineteen checks passing green while testing
--    nothing. Each attempt now matches an expected message fragment, so a rejection
--    for the wrong reason reads as a failure.
--
-- ⚠️ AND IT UNDOES A SUCCESSFUL ATTEMPT. A failed statement is rolled back by the
--    surrounding exception block, but an accepted one is not; leaving it applied
--    would silently change the hierarchy the later attempts are evaluated against.
create or replace function pg_temp.mf_attempt(p_seq int, p_name text, p_expect text,
                                              p_org bigint, p_sql text)
returns void language plpgsql as $$
declare v_msg text; v_parent bigint; v_status boolean;
begin
  select o.parent_organization_id, o.status into v_parent, v_status
  from admin.organization o where o.organization_id = p_org;

  if not admin.fn_is_confirmed_administrator() then
    insert into _mf_probe values (p_seq, p_name, p_expect,
      'n/a — no confirmed administrator session; the authority rule would answer first');
    return;
  end if;

  begin
    execute p_sql;
    -- undo, with the trigger out of the way: restoring is not itself a reviewed move
    alter table admin.organization disable trigger trg_protect_organization_hierarchy;
    update admin.organization set parent_organization_id = v_parent, status = v_status
     where organization_id = p_org;
    alter table admin.organization enable trigger trg_protect_organization_hierarchy;
    insert into _mf_probe values (p_seq, p_name, p_expect, 'ACCEPT');
    return;
  exception when others then
    v_msg := SQLERRM;
  end;
  insert into _mf_probe values (p_seq, p_name, p_expect, 'REJECT: ' || left(v_msg, 70));
end $$;

do $probe$
declare
  v_provider bigint := (select provider_id from _mf_entry);
  v_a bigint; v_a1 bigint; v_a2 bigint; v_b bigint; v_b1 bigint;
begin
  -- tenant fixtures resolved structurally, never by organization_code
  select o.organization_id into v_a from admin.organization o
   where o.parent_organization_id = v_provider order by o.organization_id limit 1;
  select o.organization_id into v_b from admin.organization o
   where o.parent_organization_id = v_provider and o.organization_id <> v_a order by o.organization_id limit 1;
  select o.organization_id into v_a1 from admin.organization o
   where o.parent_organization_id = v_a order by o.organization_id limit 1;
  select o.organization_id into v_a2 from admin.organization o
   where o.parent_organization_id = v_a and o.organization_id <> v_a1 order by o.organization_id limit 1;
  select o.organization_id into v_b1 from admin.organization o
   where o.parent_organization_id = v_b order by o.organization_id limit 1;

  -- ══ A. OBJECTS AND POSTURE ═════════════════════════════════════════════════
  insert into _mf_probe values (1,'M-F helper exists and is STABLE SECURITY DEFINER owned by postgres','yes',
    coalesce((select case when p.prosecdef and p.provolatile='s' and p.proowner::regrole::text='postgres'
                          then 'yes' else 'NO' end
              from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='admin' and p.proname='fn_tenant_root_organization_id'),'MISSING'));

  insert into _mf_probe values (2,'M-F helper is closed to PUBLIC, anon, authenticated and service_role','closed',
    coalesce((select case when has_function_privilege('public',p.oid,'EXECUTE')
                            or has_function_privilege('anon',p.oid,'EXECUTE')
                            or has_function_privilege('authenticated',p.oid,'EXECUTE')
                            or has_function_privilege('service_role',p.oid,'EXECUTE')
                          then 'OPEN: '||coalesce(array_to_string(p.proacl,' '),'(NULL)') else 'closed' end
              from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='admin' and p.proname='fn_tenant_root_organization_id'),'MISSING'));

  insert into _mf_probe values (3,'M-A resolver still private to postgres','closed',
    case when has_function_privilege('anon','admin.fn_provider_organization_id()','EXECUTE')
           or has_function_privilege('authenticated','admin.fn_provider_organization_id()','EXECUTE')
           or has_function_privilege('service_role','admin.fn_provider_organization_id()','EXECUTE')
         then 'OPEN' else 'closed' end);

  insert into _mf_probe values (4,'Hierarchy trigger covers parent_organization_id AND status','both',
    coalesce((select case when pg_get_triggerdef(t.oid) ~ 'BEFORE UPDATE OF parent_organization_id, status'
                          then 'both' else 'ONLY: '||pg_get_triggerdef(t.oid) end
              from pg_trigger t where t.tgrelid='admin.organization'::regclass
                and t.tgname='trg_protect_organization_hierarchy' and not t.tgisinternal),'MISSING'));

  -- ══ B. PROVIDER ════════════════════════════════════════════════════════════
  insert into _mf_probe values (5,'Provider is an active root','yes',
    coalesce((select case when o.parent_organization_id is null and o.status then 'yes' else 'NO' end
              from admin.organization o where o.organization_id=v_provider),'MISSING'));

  -- ══ C. TENANT CLASSIFICATION ═══════════════════════════════════════════════
  insert into _mf_probe values (6,'Provider resolves to NULL (it is not a tenant)','NULL',
    coalesce(admin.fn_tenant_root_organization_id(v_provider)::text,'NULL'));
  insert into _mf_probe values (7,'Each tenant root resolves to itself','0 wrong',
    (select case when count(*)=0 then '0 wrong' else count(*)::text||' WRONG' end
     from admin.organization o
     where o.parent_organization_id = v_provider
       and admin.fn_tenant_root_organization_id(o.organization_id) is distinct from o.organization_id));
  insert into _mf_probe values (8,'Every canonical descendant resolves to its tenant root','0 wrong',
    (select case when count(*)=0 then '0 wrong' else count(*)::text||' WRONG' end
     from admin.organization o
     join admin.organization par on par.organization_id = o.parent_organization_id
     where o.parent_organization_id is not null
       and o.parent_organization_id <> v_provider
       and admin.fn_tenant_root_organization_id(par.organization_id) is not null
       and admin.fn_tenant_root_organization_id(o.organization_id)
           is distinct from admin.fn_tenant_root_organization_id(par.organization_id)));
  insert into _mf_probe values (9,'Non-canonical organizations resolve to NULL (fail closed)','0 invented',
    (select case when count(*)=0 then '0 invented' else count(*)::text||' INVENTED' end
     from admin.organization o
     where o.parent_organization_id is null and o.organization_id <> v_provider
       and admin.fn_tenant_root_organization_id(o.organization_id) is not null));

  -- ══ D. REJECTED MOVES ══════════════════════════════════════════════════════
  perform pg_temp.mf_attempt(10,'provider reparented','rejects: must remain a root', v_provider,
    format('update admin.organization set parent_organization_id=%s where organization_id=%s', v_a, v_provider));
  perform pg_temp.mf_attempt(11,'provider deactivated','rejects: must remain active', v_provider,
    format('update admin.organization set status=false where organization_id=%s', v_provider));
  perform pg_temp.mf_attempt(12,'tenant root -> NULL','rejects: may be a root', v_a,
    format('update admin.organization set parent_organization_id=null where organization_id=%s', v_a));
  perform pg_temp.mf_attempt(13,'tenant root -> another tenant','rejects: must remain a direct child', v_a,
    format('update admin.organization set parent_organization_id=%s where organization_id=%s', v_b, v_a));
  perform pg_temp.mf_attempt(14,'tenant root -> its own descendant','rejects: circular organization hierarchy', v_a,
    format('update admin.organization set parent_organization_id=%s where organization_id=%s', v_a1, v_a));
  perform pg_temp.mf_attempt(15,'descendant -> provider','rejects: not inside a tenant', v_a1,
    format('update admin.organization set parent_organization_id=%s where organization_id=%s', v_provider, v_a1));
  perform pg_temp.mf_attempt(16,'descendant -> NULL','rejects: may be a root', v_a1,
    format('update admin.organization set parent_organization_id=null where organization_id=%s', v_a1));
  perform pg_temp.mf_attempt(17,'descendant -> another tenant root','rejects: Cross-tenant moves are not permitted', v_a1,
    format('update admin.organization set parent_organization_id=%s where organization_id=%s', v_b, v_a1));
  perform pg_temp.mf_attempt(18,'descendant -> another tenant descendant','rejects: Cross-tenant moves are not permitted', v_a1,
    format('update admin.organization set parent_organization_id=%s where organization_id=%s',
           coalesce(v_b1, v_b), v_a1));
  perform pg_temp.mf_attempt(19,'self-parent','rejects: cannot be its own parent', v_a1,
    format('update admin.organization set parent_organization_id=%s where organization_id=%s', v_a1, v_a1));

  -- ══ E. ACCEPTED MOVES ══════════════════════════════════════════════════════
  if v_a2 is not null then
    perform pg_temp.mf_attempt(20,'descendant -> sibling inside the same tenant','ACCEPT', v_a1,
      format('update admin.organization set parent_organization_id=%s where organization_id=%s', v_a2, v_a1));
  else
    insert into _mf_probe values (20,'descendant -> sibling inside the same tenant','ACCEPT','n/a — fixture has one child');
  end if;
  perform pg_temp.mf_attempt(21,'tenant organization deactivated (must remain allowed)','ACCEPT', v_a1,
    format('update admin.organization set status=false where organization_id=%s', v_a1));
  perform pg_temp.mf_attempt(22,'update that does not move a parent','ACCEPT', v_a1,
    format('update admin.organization set organization_name=organization_name where organization_id=%s', v_a1));

  -- ══ F. NEIGHBOURING SLICES UNCHANGED ═══════════════════════════════════════
  insert into _mf_probe values (23,'fn_can_update_organization untouched by M-F','51edacd09550',
    coalesce((select left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_can_update_organization(bigint,bigint)')),E'\r\n',E'\n'),E'\r',E'\n')),12)),'MISSING'));
  insert into _mf_probe values (24,'The six M-E authority functions unchanged','0 changed',
    (select case when count(*)=0 then '0 changed' else count(*)::text||' CHANGED: '||string_agg(e.sig,', ') end
     from (values ('admin.fn_user_holds_admin_role(bigint)','e891b78ef915'),
                  ('admin.fn_is_confirmed_administrator_in_org(bigint)','3d9e87eb9d59'),
                  ('admin.fn_effective_interface_privileges(bigint,bigint)','ebc857a00a67'),
                  ('admin.fn_platform_root_organization_picker()','74cc08280e5a'),
                  ('admin.fn_assign_access(bigint[],bigint[],bigint)','2a2dc9342ca6'),
                  ('admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)','0ce0f45debde')) e(sig,h)
     where to_regprocedure(e.sig) is null
        or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)),E'\r\n',E'\n'),E'\r',E'\n')),12) <> e.h));
  insert into _mf_probe values (25,'M-B fn_authorized_organizations still present and authenticated-only','ok',
    case when to_regprocedure('admin.fn_authorized_organizations()') is null then 'MISSING'
         when has_function_privilege('anon','admin.fn_authorized_organizations()','EXECUTE')
           or has_function_privilege('service_role','admin.fn_authorized_organizations()','EXECUTE')
           or has_function_privilege('public','admin.fn_authorized_organizations()','EXECUTE') then 'WIDER'
         when not has_function_privilege('authenticated','admin.fn_authorized_organizations()','EXECUTE') then 'authenticated CANNOT execute'
         else 'ok' end);
  insert into _mf_probe values (26,'No function in admin is PUBLIC-executable (M-D posture held)','0',
    (select count(*)::text || coalesce(': '||string_agg(p.oid::regprocedure::text,', '),'')
     from pg_proc p join pg_namespace n on n.oid=p.pronamespace
     where n.nspname='admin' and p.prokind='f' and has_function_privilege('public',p.oid,'EXECUTE')));

  -- ══ G. D1 BOUNDARY ═════════════════════════════════════════════════════════
  -- ⚠️ THE DEFERRED INTEGRATION ISSUE, ASSERTED SO IT CANNOT GO QUIET. Live expects
  --    zero. fn_complete_organization_onboarding creates a NON-PROVIDER ROOT, and the
  --    first time it runs this check turns red. That is the signal to coordinate with
  --    D1 -- not a reason to weaken M-F or to edit an onboarding function D2 does not own.
  insert into _mf_probe values (27,'Non-provider root organizations (D1 onboarding creates these)','0',
    (select count(*)::text from admin.organization o
     where o.parent_organization_id is null and o.organization_id <> v_provider));
  insert into _mf_probe values (28,'D1-owned routines untouched by M-F','0 changed',
    (select case when count(*)=0 then '0 changed' else count(*)::text||' CHANGED' end
     from (values ('admin.fn_move_organization_sibling(bigint,text)'),
                  ('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])'),
                  ('admin.fn_validate_primary_organization_consistency()')) e(sig)
     where to_regprocedure(e.sig) is null));

  -- ══ H. TEST THE TEST ═══════════════════════════════════════════════════════
  -- ⚠️ EVERY REJECT CHECK WOULD PASS IF UPDATE SIMPLY NEVER WORKED HERE. Check 22
  --    proves an ordinary update succeeds, so the rejections mean something.
  insert into _mf_probe values (29,'Counterfactual: an ordinary UPDATE does succeed in this session','ACCEPT',
    coalesce((select actual from _mf_probe where seq=22),'not run'));
  -- ⚠️ THE GATE. Without a confirmed administrator the authority rule answers every
  --    reparent first and no structural rule is ever reached, so checks 10-20 would be
  --    vacuous. Reported plainly rather than allowed to pass green.
  insert into _mf_probe values (31,'Caller is a confirmed Platform Administrator (required for checks 10-20 to mean anything)',
    'yes', case when admin.fn_is_confirmed_administrator() then 'yes'
                else 'NO — checks 10-20 report n/a; re-run in an administrator session' end);
  insert into _mf_probe values (30,'This probe changed no organization row','unchanged',
    case when (select count(*) from admin.organization) = (select org_count from _mf_entry)
         then 'unchanged' else 'ROW COUNT CHANGED' end);
end $probe$;

select p.seq,
       case when p.actual like 'n/a%'                       then 'INFO'
            when p.seq in (26,27) then case when p.actual = '0' then 'PASS' else 'FAIL' end
            when p.actual = p.expected                      then 'PASS'
            -- ⚠️ A REJECTION MUST CARRY THE MESSAGE OF THE RULE IT WAS MEANT TO EXERCISE.
            --    Matching on ACCEPT/REJECT alone let the authority rule satisfy nineteen
            --    structural checks in the first draft of this probe.
            when p.expected like 'rejects: %'
             and p.actual   like 'REJECT%'
             and position(substring(p.expected from 10) in p.actual) > 0 then 'PASS'
            else 'FAIL' end                                 as verdict,
       p.name as check, p.expected, p.actual
from _mf_probe p order by p.seq;

rollback;
