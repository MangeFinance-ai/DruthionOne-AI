-- Rollback for ats core schema. Refuses when business data exists; never use to "fix" a deployment.
do $$ begin
  if exists (select 1 from ats.candidate limit 1) or exists (select 1 from ats.job_opening limit 1)
     or exists (select 1 from ats.rtr_authorization limit 1) or exists (select 1 from ats.submission limit 1) then
    raise exception 'ATS_ROLLBACK_REFUSED: ATS business data exists';
  end if;
end $$;
drop schema ats cascade;
create schema ats;  -- the empty schema existed before this migration
