from typing import Any, NotRequired, TypedDict

from langchain.agents import create_agent
from langchain_core.language_models.chat_models import BaseChatModel
from langchain_core.messages import AIMessage, AnyMessage
from langchain_core.runnables import Runnable
from langgraph.graph import END, START, StateGraph

from ha.chain import build_chat_model
from ha.home_assistant import get_entity_state, search_entities
from ha.telegram import send_telegram_result


class HomeAssistantAgentState(TypedDict):
    messages: list[AnyMessage]
    answer: NotRequired[str]


def build_home_assistant_agent(
    model: BaseChatModel | None = None,
) -> Runnable[Any, Any]:
    agent = create_agent(
        model=build_chat_model(model),
        tools=[search_entities, get_entity_state],
        system_prompt=(
            "You are a read-only Home Assistant assistant. Use the available tools "
            "to look up entity states when useful. You cannot control devices or "
            "change settings; clearly say so if asked to make a change."
        ),
    )
    graph = StateGraph(HomeAssistantAgentState)

    def extract_answer(state: HomeAssistantAgentState) -> dict[str, str]:
        if not state["messages"]:
            raise RuntimeError("The agent completed without returning a message.")
        message = state["messages"][-1]
        if not isinstance(message, AIMessage) or not isinstance(message.content, str):
            raise TypeError("The agent did not return a text answer.")
        return {"answer": message.content}

    def notify_telegram(state: HomeAssistantAgentState) -> dict[str, str]:
        if "answer" not in state:
            raise RuntimeError("The agent completed without producing an answer.")
        send_telegram_result(state["answer"])
        return {}

    graph.add_node("agent", agent)
    graph.add_node("extract_answer", extract_answer)
    graph.add_node("notify_telegram", notify_telegram)
    graph.add_edge(START, "agent")
    graph.add_edge("agent", "extract_answer")
    graph.add_edge("extract_answer", "notify_telegram")
    graph.add_edge("notify_telegram", END)
    return graph.compile()
