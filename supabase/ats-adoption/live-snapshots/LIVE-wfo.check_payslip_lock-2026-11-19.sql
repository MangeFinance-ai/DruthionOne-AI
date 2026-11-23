CREATE OR REPLACE FUNCTION wfo.check_payslip_lock()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE
  v_status TEXT;
BEGIN
  IF TG_OP = 'DELETE' THEN
    SELECT status INTO v_status
      FROM wfo.wfo_payslip WHERE payslip_id = OLD.payslip_id;
    IF v_status = 'published' THEN
      RAISE EXCEPTION
        'Cannot delete lines of a published payslip (payslip_id: %)', OLD.payslip_id;
    END IF;
    RETURN OLD;
  END IF;

  SELECT status INTO v_status
    FROM wfo.wfo_payslip WHERE payslip_id = NEW.payslip_id;
  IF v_status = 'published' THEN
    RAISE EXCEPTION
      'Cannot modify lines of a published payslip (payslip_id: %)', NEW.payslip_id;
  END IF;
  RETURN NEW;
END;
$function$
