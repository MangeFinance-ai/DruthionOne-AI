-- Rollback of 20261103224500.
begin;
drop policy if exists wfo_knowledge_cfg_select on wfo.wfo_knowledge_article;
drop policy if exists wfo_knowledge_cfg_insert on wfo.wfo_knowledge_article;
drop policy if exists wfo_knowledge_cfg_update on wfo.wfo_knowledge_article;
drop policy if exists wfo_knowledge_cfg_delete on wfo.wfo_knowledge_article;
notify pgrst, 'reload schema';
commit;
