#!/usr/bin/env python3
"""Ensure .env exists and Compose-required keys are non-empty (local/CI)."""

from __future__ import annotations

import secrets
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ENV_PATH = ROOT / ".env"
EXAMPLE_PATH = ROOT / ".env.example"

# Keys that docker-compose.yml requires via ${VAR:?...} (must be non-empty).
REQUIRED = (
    "OBSIDIAN_PASSWORD",
    "OPEN_WEBUI_SECRET_KEY",
    "AUTHELIA_JWT_SECRET",
    "AUTHELIA_SESSION_SECRET",
    "AUTHELIA_STORAGE_ENCRYPTION_KEY",
    "AUTHELIA_OIDC_HMAC_SECRET",
    # Digests are real PBKDF2 hashes written by stack.sh; for CI compose config
    # only they must be non-empty placeholders.
    "AUTHELIA_OIDC_OPENWEBUI_CLIENT_SECRET_DIGEST",
    "AUTHELIA_OIDC_BESZEL_CLIENT_SECRET_DIGEST",
    "AUTHELIA_OIDC_DOZZLE_CLIENT_SECRET_DIGEST",
    "AUTHELIA_OIDC_VAULTWARDEN_CLIENT_SECRET_DIGEST",
)

# Authelia docs want long secrets in real deploys; CI/local placeholders match.
LONG_KEYS = frozenset(
    {
        "AUTHELIA_JWT_SECRET",
        "AUTHELIA_SESSION_SECRET",
        "AUTHELIA_STORAGE_ENCRYPTION_KEY",
        "AUTHELIA_OIDC_HMAC_SECRET",
    }
)


def main() -> int:
    if not EXAMPLE_PATH.is_file():
        print(f"Missing {EXAMPLE_PATH}", file=sys.stderr)
        return 1

    if not ENV_PATH.exists():
        ENV_PATH.write_text(EXAMPLE_PATH.read_text(encoding="utf-8"), encoding="utf-8")
        ENV_PATH.chmod(0o600)

    lines = ENV_PATH.read_text(encoding="utf-8").splitlines()
    values: dict[str, str] = {}
    for line in lines:
        if not line or line.lstrip().startswith("#") or "=" not in line:
            continue
        key, _, val = line.partition("=")
        values[key] = val

    updates: dict[str, str] = {}
    for key in REQUIRED:
        current = values.get(key, "")
        if current and not current.startswith("replace-with-"):
            continue
        if key.endswith("_DIGEST"):
            # Not a real digest — only satisfies Compose ${VAR:?} in CI.
            updates[key] = "ci-placeholder-digest-" + secrets.token_hex(16)
            continue
        nbytes = 48 if key in LONG_KEYS else 32
        updates[key] = secrets.token_urlsafe(nbytes)

    if not updates:
        return 0

    found: set[str] = set()
    out: list[str] = []
    for line in lines:
        if "=" in line and not line.lstrip().startswith("#"):
            key, sep, _ = line.partition("=")
            if sep and key in updates:
                out.append(f"{key}={updates[key]}")
                found.add(key)
                continue
        out.append(line)
    for key, value in updates.items():
        if key not in found:
            out.append(f"{key}={value}")

    ENV_PATH.write_text("\n".join(out) + "\n", encoding="utf-8")
    ENV_PATH.chmod(0o600)
    print(
        f"Filled Compose-required secrets in {ENV_PATH}: {', '.join(sorted(updates))}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
