"""
What agents and fixed pipelines call. The model never computes money, dates or ids: these do.

  reads.py        UserSupabase: every database read, as the signed-in user, through the call policy
  receipts.py     receipt, allocation and customer reads
  money.py        exact amounts: parsing, display, the applied/unapplied rule
  drafting.py     the receipt email: placeholders in, the receipt's own figures filled by code
  remittance.py   remittance files: checks, the transcription schema, match scoring
  extract.py      AP bill extraction: a FIXED PIPELINE, not an agent (audit rule 3)
  reports.py      report proposals: the six reports and period resolution, a fixed pipeline

Not built yet: registry.py (TOOL_REQ: tool → interface, privilege, needs_approval — today the call
policy in security/guardrails.py and each agent's requirements in agents/catalog.py play that role),
mcp_client.py (TOOL_SOURCE=mcp), fake_tools.py (TOOL_SOURCE=fake), analysis.py (explain_unpaid,
detect_duplicates).
"""
