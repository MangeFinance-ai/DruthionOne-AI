begin;
do $$ begin
  if exists (select 1 from wfo.wfo_requirement) or exists (select 1 from wfo.wfo_onboarding_item) or exists (select 1 from wfo.wfo_knowledge_article) then raise exception 'Workforce people/recruiting records exist; refusing destructive rollback.'; end if;
end $$;
drop table if exists wfo.wfo_knowledge_article;
drop table if exists wfo.wfo_onboarding_item;
drop table if exists wfo.wfo_requirement;
alter table wfo.wfo_person drop column if exists auth_user_id;
commit;
