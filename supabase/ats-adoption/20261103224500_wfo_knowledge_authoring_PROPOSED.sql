-- 20261103224500 — HR Settings → Knowledge Authoring can write articles.
--
-- wfo.wfo_knowledge_article has grants for insert/update/delete but only a READ policy, so nobody can write an
-- article and the screen is a read-only empty list. This adds permissive policies for the WFO_CFG_KNOWLEDGE
-- interface -- READ / CREATE / UPDATE / DELETE -- each limited to the caller's active organization. The existing read
-- policy is left exactly as it is. Status stays within the table's own check (draft, published, archived).
-- Rollback: rollbacks/20261103224500_..._rollback.sql drops the four policies.

begin;

do $pre$
begin
  if to_regclass('wfo.wfo_knowledge_article') is null then
    raise exception 'wfo.wfo_knowledge_article not found. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_KNOWLEDGE') then
    raise exception 'WFO_CFG_KNOWLEDGE interface not found. Nothing was changed.';
  end if;
end $pre$;

drop policy if exists wfo_knowledge_cfg_select on wfo.wfo_knowledge_article;
create policy wfo_knowledge_cfg_select on wfo.wfo_knowledge_article for select to authenticated
  using (organization_id = (select admin.fn_caller_organization_id())
         and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_KNOWLEDGE'], 'READ'));

drop policy if exists wfo_knowledge_cfg_insert on wfo.wfo_knowledge_article;
create policy wfo_knowledge_cfg_insert on wfo.wfo_knowledge_article for insert to authenticated
  with check (organization_id = (select admin.fn_caller_organization_id())
              and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_KNOWLEDGE'], 'CREATE'));

drop policy if exists wfo_knowledge_cfg_update on wfo.wfo_knowledge_article;
create policy wfo_knowledge_cfg_update on wfo.wfo_knowledge_article for update to authenticated
  using (organization_id = (select admin.fn_caller_organization_id())
         and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_KNOWLEDGE'], 'UPDATE'))
  with check (organization_id = (select admin.fn_caller_organization_id())
              and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_KNOWLEDGE'], 'UPDATE'));

drop policy if exists wfo_knowledge_cfg_delete on wfo.wfo_knowledge_article;
create policy wfo_knowledge_cfg_delete on wfo.wfo_knowledge_article for delete to authenticated
  using (organization_id = (select admin.fn_caller_organization_id())
         and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_KNOWLEDGE'], 'DELETE'));

do $post$
begin
  if (select count(*) from pg_policies where schemaname = 'wfo' and tablename = 'wfo_knowledge_article' and policyname like 'wfo\_knowledge\_cfg\_%') <> 4 then
    raise exception 'Postcheck failed: expected four wfo_knowledge_cfg_* policies.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;
