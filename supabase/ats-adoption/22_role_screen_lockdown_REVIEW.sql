-- REVIEW FILE (optional for the owner to run) -- read before running. Payroll build, file 22.
-- Owner's rule: only DTS_CORE_ADMIN and ORG_ADMIN may hold the screens
--   USER_ROLES, ACCESS_ASSIGNMENTS, ACCESS_USER_ASSIGNMENTS, ACCESS_ROLE_PERMISSIONS.
-- Scope (owner decision, 30 Oct): this file switches the four screens off (status = false, nothing is deleted) for the legacy roles
--   CREATE001 (2 people, org 180 Amazon), ROLL001 (1 person, org 180) and READ01 (nobody).
-- It deliberately does NOT touch the legacy role ADMIN: its only holder (1 person, org 2 Druthion Platform Operations) may be a
-- platform operator login. The listing below shows ADMIN as "NOT TOUCHED, owner to confirm"; check who that login is, and extend this
-- file later if it is not a platform operator. Holder counts are PEOPLE (distinct auth user and organization): admin.user_role has one
-- row per screen, so counting rows overstates them.
-- None of those people is an ORG_ADMIN or DTS_CORE_ADMIN. The three CREATE001/ROLL001 people in org 180 are also ordinary employees
-- and would lose the role screens: read the first listing before you COMMIT, and run ROLLBACK instead if it surprises you.
-- Affected roles' holders need a re-sync afterwards (Access Control -> Role Permissions -> choose the role -> Save).
--
-- Rollback: the second result prints the exact reversal as literal (role_id, interface_id, privilege_id) values.
-- Copy it into supabase/ats-adoption/rollbacks/22_role_screen_lockdown_REVIEW_rollback.sql BEFORE you commit.

begin;

do $preflight$
declare
  v_code text;
begin
  if (select count(*) from admin.application_interface
      where interface_code in ('USER_ROLES','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS')) <> 4 then
    raise exception 'ROLE_LOCKDOWN_DRIFT: one of the four role-assignment interfaces is missing.';
  end if;
  -- DTS_CORE_ADMIN and ORG_ADMIN must still hold their rows: this file never switches those off.
  foreach v_code in array array['DTS_CORE_ADMIN', 'ORG_ADMIN'] loop
    if not exists (
      select 1 from admin.role_interface_privilege rip
      join admin.role r on r.role_id = rip.role_id and r.role_code = v_code
      join admin.application_interface ai on ai.interface_id = rip.interface_id
        and ai.interface_code in ('USER_ROLES','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS')
      where rip.status = true
    ) then
      raise exception 'ROLE_LOCKDOWN_DRIFT: % holds none of the four screens; refusing to continue.', v_code;
    end if;
  end loop;
end $preflight$;

-- 1. IMPACT: every role other than the two allowed ones that holds a screen, what this file does about it, and how many PEOPLE hold it.
select r.role_code,
       case when r.role_code in ('CREATE001', 'ROLL001', 'READ01') then 'SWITCH OFF' else 'NOT TOUCHED, owner to confirm' end as action,
       ai.interface_code, p.privilege_code,
       (select count(distinct (ur.auth_user_id, ur.organization_id)) from admin.user_role ur where ur.role_id = r.role_id and ur.status = true) as active_people
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id
  and ai.interface_code in ('USER_ROLES','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS')
join admin.privilege p on p.privilege_id = rip.privilege_id
where rip.status = true and r.role_code not in ('DTS_CORE_ADMIN', 'ORG_ADMIN')
order by 2 desc, r.role_code, ai.interface_code, p.privilege_code;

-- 2. ROLLBACK TEXT: save this output as the rollback file before committing.
select 'update admin.role_interface_privilege set status = true where (role_id, interface_id, privilege_id) in ('
       || coalesce(string_agg(format('(%s, %s, %s)', rip.role_id, rip.interface_id, rip.privilege_id), ', '), '(null, null, null)')
       || ');' as rollback_sql
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id
  and ai.interface_code in ('USER_ROLES','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS')
where rip.status = true and r.role_code in ('CREATE001', 'ROLL001', 'READ01');

update admin.role_interface_privilege rip
set status = false
from admin.role r, admin.application_interface ai
where r.role_id = rip.role_id and ai.interface_id = rip.interface_id
  and ai.interface_code in ('USER_ROLES','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS')
  and rip.status = true and r.role_code in ('CREATE001', 'ROLL001', 'READ01');

do $postcheck$
begin
  if exists (
    select 1 from admin.role_interface_privilege rip
    join admin.role r on r.role_id = rip.role_id
    join admin.application_interface ai on ai.interface_id = rip.interface_id
      and ai.interface_code in ('USER_ROLES','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS')
    where rip.status = true and r.role_code in ('CREATE001', 'ROLL001', 'READ01')
  ) then
    raise exception 'ROLE_LOCKDOWN_DRIFT: postcheck failed, CREATE001, ROLL001 or READ01 still holds a role-assignment screen.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

commit;
