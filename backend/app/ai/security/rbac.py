import asyncio
from collections.abc import Iterable
from dataclasses import dataclass

from ..tools.reads import DataAccessError, UserSupabase


@dataclass(frozen=True)
class Requirement:
    """One interface privilege an agent needs. `interface_codes` is ONE interface (with its alias, if any)."""

    interface_codes: tuple[str, ...]
    privilege: str = "READ"


async def has_privilege(sb: UserSupabase, organization_id: int, requirement: Requirement) -> bool:
    """
    Asks the database, as the user, whether they hold `requirement` in the active organization.

    ⚠️ ONE INTERFACE PER CHECK, AND ANY ERROR IS "NO". This is rule 1 of the AI program:
       an agent's requirements are checked one by one with
       admin.fn_has_interface_privilege_in_org — the same helper the platform's own
       SECURITY DEFINER functions use (FULL_ACCESS expands to CREATE/READ/UPDATE/DELETE,
       never APPROVE). A refused call, a missing function or an unexpected answer all deny.
    """
    try:
        result = await sb.rpc(
            "admin",
            "fn_has_interface_privilege_in_org",
            {
                "p_organization_id": organization_id,
                "p_interface_codes": list(requirement.interface_codes),
                "p_privilege_code": requirement.privilege,
            },
        )
    except DataAccessError:
        return False
    return result is True


async def held(sb: UserSupabase, organization_id: int, requirements: Iterable[Requirement]) -> frozenset[Requirement]:
    """
    Which of `requirements` the user holds. Each distinct requirement is asked once, with
    `has_privilege` — so the same rule applies: one interface per check, any error is "no".
    """
    distinct = list(dict.fromkeys(requirements))
    answers = await asyncio.gather(*(has_privilege(sb, organization_id, r) for r in distinct))
    return frozenset(r for r, yes in zip(distinct, answers, strict=True) if yes)
