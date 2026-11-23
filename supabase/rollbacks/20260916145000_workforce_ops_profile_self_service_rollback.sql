begin;
drop policy if exists wfo_profile_update on wfo.wfo_person;
drop policy if exists wfo_profile_create on wfo.wfo_person;
drop policy if exists wfo_profile_read on wfo.wfo_person;
commit;
