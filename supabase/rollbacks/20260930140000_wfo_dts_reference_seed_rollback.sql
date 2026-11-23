-- Rollback for 20260930140000_wfo_dts_reference_seed.sql
-- Deletes only the exact seeded rows (by organization_id + code), never a blanket truncate.
begin;

do $$
declare
  v_org bigint := 18;
begin
  delete from wfo.wfo_skill where organization_id = v_org and skill_code = any(array[
    'SERVICENOW','ITSM','ITOM','CMDB','CSDM','IRE','DISCOVERY','SERVICE-MAPPING','EVENT-MANAGEMENT',
    'HRSD','EMPLOYEE-CENTER','LIFECYCLE-EVENTS','ITAM','HAM','SAM','CSM','SPM','FSM','SOURCE-TO-PAY',
    'SALES-ORDER-MANAGEMENT','INTEGRATIONHUB','REST-API','SOAP','OAUTH-2-0','MID-SERVER','UI-BUILDER',
    'WORKSPACES','FLOW-DESIGNER','ATF','NOW-ASSIST','VIRTUAL-AGENT','AI-SEARCH','GENERATIVE-AI-CONTROLLER',
    'AI-AGENT-STUDIO','MCP','AI-CONTROL-TOWER','GENERATIVE-AI','LLM','RAG','AI-AGENTS','PROMPT-ENGINEERING',
    'EMBEDDINGS','VECTOR-DATABASES','PYTHON','NODE-JS','TYPESCRIPT','JAVASCRIPT','REACT','NEXT-JS',
    'POSTGRESQL','SUPABASE','AWS','AZURE','GCP','DOCKER','KUBERNETES','TERRAFORM','GITHUB-ACTIONS',
    'CI-CD','LINUX','MONITORING','OBSERVABILITY','SRE','DEVSECOPS','PROJECT-MANAGEMENT','SCRUM','SAFE',
    'BUSINESS-ANALYSIS','REQUIREMENTS-GATHERING','SOLUTION-DESIGN','TECHNICAL-ARCHITECTURE',
    'CUSTOMER-WORKSHOPS','UAT','QUALITY-ASSURANCE'
  ]);

  delete from wfo.wfo_job where organization_id = v_org and job_code = any(array[
    'CEO','DEL-MGR','PM','SCRUM-MSTR','SN-ARCH','SN-PRIN-CONS','SN-SR-CONS','SN-CONS','SN-TECH-LEAD',
    'SN-SR-DEV','SN-DEV','SN-BA','SN-QA','SN-ADMIN','AI-ARCH','AI-ENG','AI-SR-ENG','GENAI-ENG','LLM-ENG',
    'RAG-ENG','AI-AGENT-ENG','PROD-ARCH','PROD-MGR','FULLSTACK-ENG','FE-ENG','BE-ENG','QA-AUTO-ENG',
    'DEVOPS-ARCH','DEVOPS-ENG','CLOUD-ARCH','CLOUD-ENG','PLATFORM-ENG','SRE','HR-ADMIN','HRBP',
    'RECRUITER','TA-MGR','FIN-MGR','ACCOUNTANT','BDM','SALES-EXEC','ACCT-MGR','MKTG-SPEC','OPS-MGR'
  ]);

  delete from wfo.wfo_department where organization_id = v_org and department_code = any(array[
    'CONS-SNC','CONS-BA','CONS-QE','CONS-DM','PROD-SNB','PROD-AI'
  ]);
  delete from wfo.wfo_department where organization_id = v_org and department_code = any(array[
    'EXEC','CONS-DEL','PROD-ENG','AI-ENG','CLOUD-OPS','TALENT-ACQ','HR','FIN-ACC','SALES-BD','MKTG','OPS'
  ]);
end $$;

commit;
