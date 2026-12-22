import os
from typing import Any, TypedDict, TypeGuard, cast
from urllib.parse import quote

import httpx
from langchain_core.tools import tool


class HomeAssistantState(TypedDict):
    entity_id: str
    state: str
    last_changed: str
    attributes: dict[str, Any]


def _api_get(path: str) -> object:
    token = os.getenv("HOME_ASSISTANT_TOKEN", "").strip()
    if not token:
        raise RuntimeError(
            "Set HOME_ASSISTANT_TOKEN in .env to use Home Assistant tools."
        )

    base_url = os.getenv("HOME_ASSISTANT_URL", "http://localhost:8123").rstrip("/")
    response = httpx.get(
        f"{base_url}/api/{path}",
        headers={"Authorization": f"Bearer {token}"},
        timeout=10,
    )
    response.raise_for_status()
    return response.json()


def _is_home_assistant_state(value: object) -> TypeGuard[HomeAssistantState]:
    if not isinstance(value, dict):
        return False

    record = cast(dict[str, object], value)
    attributes = record.get("attributes", {})
    return (
        isinstance(record.get("entity_id"), str)
        and isinstance(record.get("state"), str)
        and isinstance(record.get("last_changed"), str)
        and isinstance(attributes, dict)
    )


def _parse_state(value: object) -> HomeAssistantState:
    if not _is_home_assistant_state(value):
        raise RuntimeError("Home Assistant returned an invalid entity state.")
    return value


def _state_summary(state: HomeAssistantState) -> dict[str, str]:
    attributes = state.get("attributes", {})
    entity_id = str(state["entity_id"])
    summary = {
        "entity_id": entity_id,
        "name": str(attributes.get("friendly_name") or entity_id),
        "state": str(state["state"]),
        "last_changed": str(state["last_changed"]),
    }
    unit = attributes.get("unit_of_measurement")
    if unit is not None:
        summary["unit_of_measurement"] = str(unit)
    return summary


@tool
def search_entities(query: str) -> list[dict[str, str]]:
    """Find up to 20 Home Assistant entities by ID or friendly name."""
    if not query.strip():
        raise ValueError("Search query must not be empty.")

    response = _api_get("states")
    if not isinstance(response, list):
        raise TypeError("Home Assistant returned an invalid state list.")

    normalized_query = query.casefold()
    matches: list[dict[str, str]] = []
    for item in cast(list[object], response):
        summary = _state_summary(_parse_state(item))
        if (
            normalized_query in summary["entity_id"].casefold()
            or normalized_query in summary["name"].casefold()
        ):
            matches.append(summary)
            if len(matches) == 20:
                break
    return matches


@tool
def get_entity_state(entity_id: str) -> dict[str, str]:
    """Read the current state of one Home Assistant entity. This tool cannot change it."""
    if not entity_id.strip():
        raise ValueError("Entity ID must not be empty.")

    state = _parse_state(_api_get(f"states/{quote(entity_id, safe='')}"))
    return _state_summary(state)
