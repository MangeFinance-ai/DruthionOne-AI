"""
LangGraph StateGraphs for flows with explicit branches. NOT BUILT YET.

  state.py              AgentState, ThreadInfo
  approvals.py          ApprovalBinding: user, org, payload hash, expiry, idempotency key
  invoice_graph.py      multi-step invoice creation, when one agent is not enough
  bill_intake_graph.py  extract → validate → dry-run; a fixed pipeline (tools/extract.py is its first step)
"""
