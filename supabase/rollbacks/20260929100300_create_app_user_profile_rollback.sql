-- Rollback for 20260929100300_create_app_user_profile.sql
--
-- Drops the layer-2 App User creation RPC. Rows it wrote are left alone -- they are real app
-- users with real login identities, and removing them is a user-lifecycle decision.
--
-- ⚠️ RUNNING THIS RESTORES A BROKEN "NEW APP USER". Without this function the only create path
--    is the raw admin.app_user insert in AppUserForm.tsx, which fails on every submit with
--    23502 null value in column "user_code" and, if it did save, would produce a profile with no
--    login identity, no membership and no role. Revert the frontend and
--    supabase/functions/create-app-user together with this, and understand that the feature is
--    non-functional either way.

begin;

drop function if exists admin.fn_create_app_user_profile(uuid, bigint, text, text, text, text, bigint);

commit;

notify pgrst, 'reload schema';
