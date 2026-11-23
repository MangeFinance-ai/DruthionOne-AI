"""
Everything the model touches. File map and status, following "DruthionOne Backend Structure".

  agents/         one file per agent; catalog.py is the registry          receipt_message, remittance_match built
  tools/          what agents and pipelines call                          reads, receipts, drafting, remittance,
                                                                          extract, reports, money built
  prompts/        system prompts, base rules, injection fixtures          built
  security/       auth (JWT), identity, RBAC, guardrails                  built; pii.py not built
  memory/         conversation ownership; checkpointer later              thread_store built
  observability/  the audit line; logs, traces and cost later             audit built
  graphs/         LangGraph flows (approvals, bill intake)                not built
  rag/            policy search over pgvector                             blocked: ai_kb migration
  evals/          the four 100% gates and quality evals                   not built (tests/ covers the gates today)

The model factory is app/models/llm.py. README.md here describes the AI routes in full.
"""
