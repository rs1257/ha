import os
from typing import Any, cast

import httpx
from fastapi import FastAPI, HTTPException
from langchain_core.messages import HumanMessage
from pydantic import BaseModel, Field

from ha.agent import build_home_assistant_agent
from ha.graph import build_graph


class QuestionRequest(BaseModel):
    question: str = Field(min_length=1, max_length=4000)


class AnswerResponse(BaseModel):
    answer: str


app = FastAPI(title="Home Assistant Assistant")
chatbot = build_graph()
home_assistant_agent = build_home_assistant_agent()


def _answer_response(result: Any) -> AnswerResponse:
    if not isinstance(result, dict):
        raise TypeError("The graph returned an invalid result.")
    answer = cast(dict[str, object], result).get("answer")
    if not isinstance(answer, str):
        raise TypeError("The graph completed without producing an answer.")
    return AnswerResponse(answer=answer)


def _clean_question(request: QuestionRequest) -> str:
    question = request.question.strip()
    if not question:
        raise HTTPException(status_code=422, detail="Question must not be blank.")
    return question


@app.get("/health")
def health() -> dict[str, str]:
    return {"status": "ok"}


@app.get("/ready")
def readiness() -> dict[str, str]:
    ollama_url = os.getenv("OLLAMA_BASE_URL", "http://localhost:11434").rstrip("/")
    try:
        response = httpx.get(f"{ollama_url}/api/tags", timeout=2.0)
        response.raise_for_status()
    except httpx.HTTPError as error:
        raise HTTPException(status_code=503, detail="Ollama is unavailable.") from error

    payload = response.json()
    model_entries = payload.get("models", []) if isinstance(payload, dict) else []
    available_models = {
        model["name"]
        for model in model_entries
        if isinstance(model, dict) and isinstance(model.get("name"), str)
    }
    configured_model = os.getenv("OLLAMA_MODEL", "llama3.2")
    expected_model = (
        configured_model if ":" in configured_model else f"{configured_model}:latest"
    )
    if expected_model not in available_models:
        raise HTTPException(
            status_code=503,
            detail=f"Configured Ollama model '{configured_model}' is not available.",
        )
    return {"status": "ready"}


@app.post("/chatbot", response_model=AnswerResponse)
def ask_chatbot(request: QuestionRequest) -> AnswerResponse:
    result = chatbot.invoke({"question": _clean_question(request)})
    return _answer_response(result)


@app.post("/agent", response_model=AnswerResponse)
def ask_home_assistant_agent(request: QuestionRequest) -> AnswerResponse:
    result = home_assistant_agent.invoke(
        {"messages": [HumanMessage(content=_clean_question(request))]}
    )
    return _answer_response(result)
