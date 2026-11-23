-- Corrective fix: installation_state.completed_by_user_id was created with a plain FK (implicit
-- NO ACTION), which blocks deleting the very app_user row it records -- exactly the FK violation
-- hit when attempting the guarded Havi test-reset in supabase/RUNBOOK.md. Every other "who did
-- this" reference in this schema (impersonation_audit, password_admin_audit) already uses
-- ON DELETE SET NULL for this reason; this brings installation_state in line with that
-- convention. "Who completed setup" staying accurate for a still-existing admin, and going null
-- if that admin is later removed, is the correct behavior either way -- setup_completed itself
-- is untouched by this change.

begin;

alter table app_audit.installation_state drop constraint installation_state_completed_by_user_id_fkey;
alter table app_audit.installation_state
  add constraint installation_state_completed_by_user_id_fkey
  foreign key (completed_by_user_id) references admin.app_user (user_id) on delete set null;

commit;
