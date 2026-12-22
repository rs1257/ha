import os
from collections.abc import Iterator
from typing import Any, cast

import httpx


def _is_auto_send_enabled() -> bool:
    value = os.getenv("TELEGRAM_AUTO_SEND", "false").strip().casefold()
    if value in {"1", "true", "yes", "on"}:
        return True
    if value in {"", "0", "false", "no", "off"}:
        return False
    raise ValueError("TELEGRAM_AUTO_SEND must be a boolean value.")


def _message_chunks(text: str) -> Iterator[str]:
    remaining = text
    while len(remaining) > 4000:
        split_at = remaining.rfind(" ", 0, 4000)
        if split_at <= 0:
            split_at = 4000
        yield remaining[:split_at]
        remaining = remaining[split_at:].lstrip()
    if remaining:
        yield remaining


def send_telegram_result(text: str) -> None:
    if not _is_auto_send_enabled():
        return
    if not text.strip():
        raise ValueError("Cannot send an empty result to Telegram.")

    token = os.getenv("TELEGRAM_BOT_TOKEN", "").strip()
    chat_id = os.getenv("TELEGRAM_CHAT_ID", "").strip()
    if not token or not chat_id:
        raise RuntimeError(
            "Set TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID before enabling Telegram."
        )

    url = f"https://api.telegram.org/bot{token}/sendMessage"
    for chunk in _message_chunks(text):
        try:
            response = httpx.post(
                url,
                json={"chat_id": chat_id, "text": chunk},
                timeout=10,
            )
            response.raise_for_status()
        except httpx.HTTPStatusError as error:
            raise RuntimeError(
                f"Telegram returned HTTP {error.response.status_code}."
            ) from None
        except httpx.RequestError as error:
            raise RuntimeError(
                f"Telegram request failed ({type(error).__name__})."
            ) from None
        payload: Any = response.json()
        if (
            not isinstance(payload, dict)
            or cast(dict[str, object], payload).get("ok") is not True
        ):
            raise RuntimeError("Telegram rejected a result message.")
