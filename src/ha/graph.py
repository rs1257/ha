from typing import NotRequired, TypedDict

from langchain_core.runnables import Runnable
from langgraph.graph import END, START, StateGraph

from ha.chain import build_chain
from ha.telegram import send_telegram_result


class AssistantState(TypedDict):
    question: str
    answer: NotRequired[str]


def build_graph(
    answer_chain: Runnable[dict[str, str], str] | None = None,
) -> Runnable[AssistantState, AssistantState]:
    chain = answer_chain if answer_chain is not None else build_chain()
    graph = StateGraph(AssistantState)

    def generate_answer(state: AssistantState) -> dict[str, str]:
        return {"answer": chain.invoke({"question": state["question"]})}

    def notify_telegram(state: AssistantState) -> dict[str, str]:
        if "answer" not in state:
            raise RuntimeError("The graph completed without producing an answer.")
        send_telegram_result(state["answer"])
        return {}

    graph.add_node("generate_answer", generate_answer)
    graph.add_node("notify_telegram", notify_telegram)
    graph.add_edge(START, "generate_answer")
    graph.add_edge("generate_answer", "notify_telegram")
    graph.add_edge("notify_telegram", END)
    return graph.compile()
