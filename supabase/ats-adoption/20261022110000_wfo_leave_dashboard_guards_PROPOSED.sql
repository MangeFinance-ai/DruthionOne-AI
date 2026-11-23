-- PROPOSED ONLY. Harden the live self-scoped dashboard without changing its return contract.
-- Live source fingerprint: wfo.fn_my_leave_dashboard() md5 3866931f5e2c2fa52a59e04163c8dc06 (aggregate fix applied live).
-- Rollback: supabase/ats-adoption/rollbacks/20261022110000_wfo_leave_dashboard_guards_PROPOSED_rollback.sql
-- Verify: supabase/wfo-timesheets/05_verify_leave_dashboard_guards_readonly.sql
begin;

do $preflight$
declare v_oid oid; v_md5 text;
begin
  v_oid := to_regprocedure('wfo.fn_my_leave_dashboard()');
  if v_oid is null then raise exception 'WFO_LEAVE_DASHBOARD_DRIFT: fn_my_leave_dashboard() is missing'; end if;
  select md5(pg_get_functiondef(v_oid)) into v_md5;
  if v_md5 <> '3866931f5e2c2fa52a59e04163c8dc06' then
    raise exception 'WFO_LEAVE_DASHBOARD_DRIFT: expected md5 3866931f5e2c2fa52a59e04163c8dc06, found %', v_md5;
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null
     or to_regprocedure('wfo.fn_current_employee_id()') is null then
    raise exception 'WFO_LEAVE_DASHBOARD_DRIFT: required session and identity helper signature is missing';
  end if;
end $preflight$;

CREATE OR REPLACE FUNCTION wfo.fn_my_leave_dashboard()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'wfo', 'admin', 'pg_temp'
AS $function$
DECLARE
    v_org  bigint := admin.fn_caller_organization_id();
    v_emp  uuid   := wfo.fn_current_employee_id();
    v_year int    := EXTRACT(YEAR FROM CURRENT_DATE);
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Authentication is required.' USING ERRCODE = '28000';
    END IF;
    IF admin.fn_session_must_change_password() THEN
        RAISE EXCEPTION 'You must change your temporary password before using this service.' USING ERRCODE = '42501', HINT = 'must_change_password';
    END IF;
    IF v_org IS NULL THEN
        RAISE EXCEPTION 'No active organization.' USING ERRCODE = '42501';
    END IF;
    -- My Leave is reachable through either self-service interface (WFO_MY_LEAVE, or the WFO_LEAVE page the
    -- Home card uses); requiring only one would lock out roles granted the other. coalesce: NULL reads as "no".
    IF NOT (coalesce(admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_LEAVE']::text[], 'READ'), false)
         OR coalesce(admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_LEAVE']::text[], 'READ'), false)) THEN
        RAISE EXCEPTION 'Not authorized to view your leave.' USING ERRCODE = '42501';
    END IF;
    IF v_emp IS NULL OR NOT EXISTS (
        SELECT 1 FROM wfo.wfo_employee e
        WHERE e.employee_id = v_emp AND e.organization_id = v_org AND e.auth_user_id = auth.uid()
          AND e.employment_status IN ('active', 'on_leave', 'on_notice')
    ) THEN
        RAISE EXCEPTION 'An active employee record is required.' USING ERRCODE = '42501';
    END IF;

    RETURN jsonb_build_object(
        'balances', COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'leave_type_id',   b.leave_type_id,
                    'leave_type_code', b.leave_type_code,
                    'leave_type_name', b.leave_type_name,
                    'is_paid',         b.is_paid,
                    'leave_year',      v_year,
                    'accrued',         b.accrued,
                    'used',            b.used,
                    'balance',         b.balance,
                    'pending_days',    b.pending_days
                ) ORDER BY b.leave_type_name
            )
            FROM (
                SELECT lt.leave_type_id, lt.leave_type_code, lt.leave_type_name, lt.is_paid,
                       -- L2 ledger CHECK constraints use uppercase entry codes (ENTITLEMENT, OPENING,
                       -- ADJUSTMENT, CARRY_FORWARD, USAGE); match the live vocabulary here.
                       COALESCE(SUM(ll.amount) FILTER (WHERE ll.entry_type IN ('ENTITLEMENT','OPENING','ADJUSTMENT','CARRY_FORWARD')), 0) AS accrued,
                       -- USAGE is negative; a USAGE_REVERSAL (cancelled approved leave) gives the days back.
                       -COALESCE(SUM(ll.amount) FILTER (WHERE ll.entry_type IN ('USAGE','USAGE_REVERSAL')), 0) AS used,
                       COALESCE(SUM(ll.amount), 0) AS balance,
                       COALESCE((
                           SELECT SUM(lr.days)
                           FROM wfo.wfo_leave_request lr
                           WHERE lr.employee_id = v_emp
                             AND lr.organization_id = v_org
                             AND lr.leave_type_id = lt.leave_type_id
                             AND lr.leave_year = v_year
                             AND lr.status = 'pending'
                       ), 0) AS pending_days
                FROM wfo.wfo_leave_type lt
                LEFT JOIN wfo.wfo_leave_ledger ll
                    ON ll.leave_type_id = lt.leave_type_id
                   AND ll.employee_id = v_emp
                   AND ll.organization_id = v_org
                   AND ll.leave_year = v_year
                WHERE lt.organization_id = v_org
                  AND lt.is_active = true
                GROUP BY lt.leave_type_id, lt.leave_type_code, lt.leave_type_name, lt.is_paid
            ) b
        ), '[]'::jsonb),

        'history', COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'leave_request_id', lr.leave_request_id,
                    'leave_type',       lr.leave_type,
                    'leave_type_id',    lr.leave_type_id,
                    'start_date',       lr.start_date,
                    'end_date',         lr.end_date,
                    'days',             lr.days,
                    'reason',           lr.reason,
                    'status',           lr.status,
                    'submitted_at',     lr.submitted_at,
                    'decided_at',       lr.decided_at,
                    'decision_note',    lr.decision_note,
                    'cancellable',      lr.status = 'pending'
                ) ORDER BY lr.submitted_at DESC
            )
            FROM (
                SELECT * FROM wfo.wfo_leave_request
                WHERE employee_id = v_emp AND organization_id = v_org
                ORDER BY submitted_at DESC LIMIT 50
            ) lr
        ), '[]'::jsonb)
    );
END;
$function$
;

revoke all on function wfo.fn_my_leave_dashboard() from public, anon;
grant execute on function wfo.fn_my_leave_dashboard() to authenticated;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_my_leave_dashboard()', 'EXECUTE') then
    raise exception 'WFO_LEAVE_DASHBOARD_POSTCHECK_FAILED: anon can execute';
  end if;
  if exists (select 1 from aclexplode((select proacl from pg_proc where oid = to_regprocedure('wfo.fn_my_leave_dashboard()'))) a where a.grantee = 0 and a.privilege_type = 'EXECUTE') then
    raise exception 'WFO_LEAVE_DASHBOARD_POSTCHECK_FAILED: PUBLIC can execute';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_my_leave_dashboard()', 'EXECUTE') then
    raise exception 'WFO_LEAVE_DASHBOARD_POSTCHECK_FAILED: authenticated execute missing';
  end if;
end $postcheck$;
notify pgrst, 'reload schema';
commit;
