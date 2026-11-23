"""
One file per agent. catalog.py is the single registry of what runs (AGENTS) and what each needs.

  catalog.py            AgentSpec, RunContext, RunInput, AGENTS
  receipt_message.py    "Draft receipt email"   MFIN_MI_RECEIPT READ   built
  remittance_match.py   "Match a remittance"    MFIN_MI_RECEIPT READ   built
  evidence.py           the evidence labels both receipt agents attach
  executor.py           the chat engine's contract (ChatEngine) and how its outcome is shown

Not built yet (from the structure document), each arriving with its code:
  coordinator.py        route(message, agent, available): keyword first, an LLM router later
  executor.py           build_agent(), run_turn(), resume_turn(): the engine that fills the contract above
  ar_assistant.py       get_invoice_status, list_overdue, payment_history      MFIN_MI_INVOICE READ
  invoice_assistant.py  find_customer → create_invoice_draft (pauses)          MFIN_MI_INVOICE CREATE
  ap_assistant.py       detect_duplicate_bills                                 MFIN_MO_INVOICE READ
  recon_assistant.py    propose_bank_matches                                   blocked: screen not built
  gl_assistant.py       scan_journal_anomalies                                 blocked: D8 accountant session
  hr_assistant.py       list_onboarding, list_offboarding, missing_paperwork   blocked: WFO screens
  policy_assistant.py   search_policies                                        blocked: ai_kb + pgvector
  report_assistant.py   propose_report_definition                              later (Track E)

⚠️ An agent id must match src/features/mfin/ai/agent-registry.ts; tests/ai/test_registry_parity.py checks it.
"""
