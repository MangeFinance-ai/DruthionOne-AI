-- APPLIED LIVE: 2026-10-22. This records the manual production fix; do not replay against the fixed database.
-- Old function md5: cb8bc80a32a66a28790cc28c371e0b92. New function md5: 3866931f5e2c2fa52a59e04163c8dc06.
begin;

do $guard$
declare v_md5 text;
begin
  select md5(pg_get_functiondef(p.oid)) into v_md5
  from pg_proc p where p.oid = to_regprocedure('wfo.fn_my_leave_dashboard()');
  if v_md5 is null then
    raise exception 'WFO_LEAVE_DASHBOARD_FIX: wfo.fn_my_leave_dashboard() not found';
  end if;
  if v_md5 <> 'cb8bc80a32a66a28790cc28c371e0b92' then
    raise exception 'WFO_LEAVE_DASHBOARD_FIX: live function changed (md5 %); nothing applied', v_md5;
  end if;
end
$guard$;

CREATE OR REPLACE FUNCTION wfo.fn_my_leave_dashboard()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
DECLARE
    v_org  bigint := admin.fn_caller_organization_id();
    v_emp  uuid   := wfo.fn_current_employee_id();
    v_year int    := EXTRACT(YEAR FROM CURRENT_DATE);
BEGIN
    IF v_org IS NULL OR v_emp IS NULL THEN
        RAISE EXCEPTION 'Active organization or employee not found.' USING ERRCODE = '42501';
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
                       COALESCE(SUM(ll.amount) FILTER (WHERE ll.entry_type IN ('accrual','opening','adjustment','carry_forward')), 0) AS accrued,
                       -COALESCE(SUM(ll.amount) FILTER (WHERE ll.entry_type = 'debit'), 0) AS used,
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
$function$;

commit;
