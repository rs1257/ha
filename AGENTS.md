# Agent context

## Project

This is a private, single-user Home Assistant assistant. It uses Python 3.12,
LangChain, LangGraph, a local Ollama model by default, and FastAPI for its
Docker HTTP API.

## Architecture

- `src/ha/graph.py` builds the chatbot graph.
- `src/ha/agent.py` builds the Home Assistant tool-using agent graph.
- `src/ha/home_assistant.py` contains read-only Home Assistant tools.
- `src/ha/api.py` exposes `/health`, `/chatbot`, and `/agent`.
- `src/ha/studio.py` exposes the graphs to the local LangGraph Studio server.
- `src/ha/telegram.py` sends results only when `TELEGRAM_AUTO_SEND` is enabled.

Keep the Home Assistant integration read-only. Do not add service calls or
other state-changing operations to its tools. Telegram auto-send must remain
disabled by default.

## Security and configuration

- Never put credentials, tokens, or private URLs with embedded credentials in
  source, documentation, tests, or example configuration.
- Read secrets from environment variables. `.env` and `.env.*` are ignored;
  `.env.example` must contain placeholders only.
- The Docker API is bound to localhost. Do not expose it on a wider interface
  without adding appropriate authentication and transport security.
- LangSmith tracing can include prompts and tool results. Keep Docker tracing
  disabled by default and avoid sending sensitive data to traces.

## Development

- Use `mise` and `uv` for project tools and Python dependencies.
- Run `mise run hooks` for Ruff, tests, secret scanning, container and shell
  checks, and other configured validations.
- Run tests with `env LANGSMITH_TRACING=false uv run python -m unittest discover -s tests -v`.
- Keep `uv.lock` synchronized when changing `pyproject.toml`.
- `mise run studio` is for local graph development; Docker runs the FastAPI
  service.
- Update the README when changing setup, API, or operational behavior.
