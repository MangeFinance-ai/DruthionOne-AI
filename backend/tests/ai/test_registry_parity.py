import re
from pathlib import Path

from app.ai.agents.catalog import AGENTS

FRONTEND_REGISTRY = Path(__file__).resolve().parents[3] / "src" / "features" / "mfin" / "ai" / "agent-registry.ts"


def frontend_agents() -> dict[str, tuple[str, str]]:
    """id -> (interfaceCode, action), read from the TypeScript registry's object literals."""
    source = FRONTEND_REGISTRY.read_text(encoding="utf-8")
    found: dict[str, tuple[str, str]] = {}
    for match in re.finditer(r"\{([^{}]*?)\}", source, flags=re.S):
        body = match.group(1)
        agent_id = re.search(r"id: '([a-z_]+)'", body)
        code = re.search(r"interfaceCode: '([A-Z0-9_]+)'", body)
        action = re.search(r"action: '([A-Z_]+)'", body)
        if agent_id and code and action:
            found[agent_id.group(1)] = (code.group(1), action.group(1))
    return found


def test_every_service_agent_is_registered_in_the_frontend_with_the_same_privilege() -> None:
    """
    ⚠️ TWO LISTS, ONE ANSWER. The frontend registry decides what is OFFERED (with
       hasPrivilege); this service decides what RUNS (with fn_has_interface_privilege_in_org).
       If they named different interfaces a button could appear that always fails, or —
       worse — a run could be allowed on a weaker privilege than the button implies.
    """
    frontend = frontend_agents()
    for agent_id, spec in AGENTS.items():
        assert agent_id in frontend, f"{agent_id} is not in agent-registry.ts"
        requirement = spec.requirements[0]
        assert frontend[agent_id] == (requirement.interface_codes[0], requirement.privilege)
