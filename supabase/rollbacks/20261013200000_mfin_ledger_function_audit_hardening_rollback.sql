-- Rollback for 20261013200000_mfin_ledger_function_audit_hardening.sql
--
-- Restores mfin.fn_mfin_resolve_book(bigint,text) to its pre-20261013200000 body (20260930232000's original, verbatim):
-- no internal check against admin.fn_caller_organization_id(), trusting p_organization_id completely. Grants are left
-- exactly as they are (revoked from authenticated/anon, granted to service_role) -- this migration never touched them
-- and this rollback does not either.
--
-- NOT APPLIED to any database.

begin;

do $$
begin
  if to_regprocedure('mfin.fn_mfin_resolve_book(bigint,text)') is null then
    raise exception 'ROLLBACK PREFLIGHT FAILED: mfin.fn_mfin_resolve_book(bigint,text) does not exist. Nothing was changed.';
  end if;
end $$;

create or replace function mfin.fn_mfin_resolve_book(p_organization_id bigint, p_book_code text)
returns uuid
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_book uuid; v_code text := nullif(btrim(coalesce(p_book_code, '')), '');
begin
  if v_code is not null then
    select ab.id into v_book from mfin.accounting_book ab
    where ab.organization_id = p_organization_id and upper(ab.book_code) = upper(v_code)
    order by (ab.status = 'ACTIVE') desc, ab.created_at limit 1;
    if v_book is null then
      raise exception 'No accounting book with code "%" exists in this organization.', v_code using errcode = 'no_data_found';
    end if;
    return v_book;
  end if;
  select ab.id into v_book from mfin.accounting_book ab
  where ab.organization_id = p_organization_id and ab.status = 'ACTIVE'
  order by ab.created_at, ab.id limit 1;
  return v_book;
end $$;

do $$
begin
  if position('fn_mfin_resolve_book was called with an organization' in
      (select pg_get_functiondef('mfin.fn_mfin_resolve_book(bigint,text)'::regprocedure))) <> 0 then
    raise exception 'ROLLBACK POSTCONDITION FAILED: the hardening guard is still present after rollback.';
  end if;
  raise notice 'ROLLBACK POSTCONDITIONS PASSED.';
end $$;

commit;

notify pgrst, 'reload schema';
