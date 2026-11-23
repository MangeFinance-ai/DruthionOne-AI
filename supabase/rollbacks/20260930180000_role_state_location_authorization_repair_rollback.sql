-- Rollback for 20260930180000_role_state_location_authorization_repair.sql
--
-- Safe: restores role_select and fn_can_view_role to their pre-migration shape, drops the
-- write policies and objects this migration added, and leaves every table and every row of data
-- untouched. Does NOT drop admin.access_change_audit if it already holds rows written by
-- fn_remove_access -- see the guard below; run the delete manually first if you are certain no
-- removal history needs to survive.

begin;

-- PART 6 reversal -- views back to the default (owner-evaluated) mode.
alter view admin.v_organization_user_access set (security_invoker = false);
alter view admin.v_user_effective_access set (security_invoker = false);
alter view admin.v_organization_application_hierarchy set (security_invoker = false);

-- PART 5 reversal -- Remove Access.
revoke all on function admin.fn_remove_access(bigint, bigint, bigint) from authenticated;
drop function if exists admin.fn_remove_access(bigint, bigint, bigint);

drop policy if exists access_change_audit_select on admin.access_change_audit;

do $$
begin
  if exists (select 1 from admin.access_change_audit limit 1) then
    raise notice 'admin.access_change_audit holds removal-history rows; table left in place. Drop it manually with `drop table admin.access_change_audit;` only if that history does not need to survive.';
  else
    drop table if exists admin.access_change_audit;
  end if;
end $$;

-- PART 4 reversal -- organization_location back to zero policies (its pre-migration state).
drop policy if exists organization_location_select on admin.organization_location;
drop policy if exists organization_location_insert on admin.organization_location;
drop policy if exists organization_location_update on admin.organization_location;
drop policy if exists organization_location_delete on admin.organization_location;

-- PART 3 reversal -- state/country/city back to read-only.
drop policy if exists state_insert on admin.state;
drop policy if exists state_update on admin.state;
drop policy if exists state_delete on admin.state;
drop policy if exists country_insert on admin.country;
drop policy if exists country_update on admin.country;
drop policy if exists country_delete on admin.country;
drop policy if exists city_insert on admin.city;
drop policy if exists city_update on admin.city;
drop policy if exists city_delete on admin.city;

alter table admin.state drop constraint if exists state_country_id_state_code_key;
alter table admin.city drop constraint if exists city_state_id_city_code_key;

-- PART 2 reversal -- FULL_ACCESS privilege row. Only removed if nothing references it yet, so a
-- role that has since been granted FULL_ACCESS is never left with a dangling grant.
do $$
begin
  if not exists (
    select 1 from admin.role_interface_privilege rip
    join admin.privilege p on p.privilege_id = rip.privilege_id
    where p.privilege_code = 'FULL_ACCESS'
  ) then
    delete from admin.privilege where privilege_code = 'FULL_ACCESS';
  else
    raise notice 'FULL_ACCESS privilege is referenced by at least one role_interface_privilege row; left in place.';
  end if;
end $$;

-- PART 1 reversal -- role_select and fn_can_view_role back to their pre-migration definitions.
drop policy if exists role_select on admin.role;
create policy role_select on admin.role
for select
using (admin.fn_can_view_role(role_id));

drop function if exists admin.fn_can_view_role_row(bigint, text, bigint, boolean);

create or replace function admin.fn_can_view_role(p_role_id bigint)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$

    SELECT
        p_role_id IS NOT NULL

        AND EXISTS (

            SELECT 1

            FROM admin.role r

            WHERE r.role_id = p_role_id
              AND r.status = true

              AND (

                  -- Platform Root sees everything.
                  admin.fn_is_confirmed_administrator()

                  OR

                  -- Global/system templates are visible only when they
                  -- are enabled for an organization the caller can access.
                  (
                      r.organization_id IS NULL

                      AND EXISTS (
                          SELECT 1

                          FROM admin.organization_role oro

                          WHERE oro.role_id = r.role_id
                            AND oro.status = true
                            AND admin.fn_can_access_organization(
                                oro.organization_id
                            )
                      )
                  )

                  OR

                  -- Organization-owned role.
                  (
                      r.organization_id IS NOT NULL

                      AND admin.fn_can_access_organization(
                          r.organization_id
                      )
                  )

              )
        );

$function$;

commit;

notify pgrst, 'reload schema';
