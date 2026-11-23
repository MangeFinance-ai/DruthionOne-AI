-- Rollback for 20261007180000_uuid_native_user_requests.sql: restores the exact prior bodies and drops the new functions.
begin;
drop function if exists wfo.fn_default_employee_role(bigint);

drop function if exists admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, uuid, date, uuid);

drop function if exists admin.fn_submit_user_creation_request_with_assignments(text, text, text, text, text, text, text, uuid, date, jsonb);

CREATE OR REPLACE FUNCTION admin.fn_approve_user_creation_request(p_request_id bigint)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may approve user creation requests.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Submitted' then
    raise exception 'Only a Submitted request can be approved (this one is %).', v_row.status;
  end if;

  update admin.user_creation_request
  set status = 'Approved', approved_by_user_id = v_caller_user_id, approved_by_auth_user_id = auth.uid(), approved_at = now()
  where user_creation_request_id = p_request_id
  returning * into v_row;

  return v_row;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_reject_user_creation_request(p_request_id bigint, p_reason text)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may reject user creation requests.';
  end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'A rejection reason is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status not in ('Submitted', 'Approved') then
    raise exception 'Only a Submitted or Approved request can be rejected (this one is %).', v_row.status;
  end if;

  update admin.user_creation_request
  set status = 'Rejected', rejected_by_user_id = v_caller_user_id, rejected_by_auth_user_id = auth.uid(), rejection_reason = btrim(p_reason)
  where user_creation_request_id = p_request_id
  returning * into v_row;

  return v_row;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_user_creation_request_record_status_history()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
begin
  if new.status is distinct from old.status then
    insert into admin.user_creation_request_status_history (
      user_creation_request_id, previous_status, next_status, changed_by_user_id, changed_at, reason
    ) values (
      new.user_creation_request_id,
      old.status,
      new.status,
      admin.fn_caller_user_id(),
      now(),
      case when new.status = 'Rejected' then new.rejection_reason else null end
    );
  end if;
  return new;
end
$function$;

drop function if exists admin.fn_provision_employee_from_request(bigint, uuid);
commit;
notify pgrst, 'reload schema';
