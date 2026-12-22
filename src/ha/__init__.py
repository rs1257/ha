import argparse

from ha.graph import build_graph


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Ask the local Ollama model a question."
    )
    parser.add_argument("question", nargs="*", help="Question to send to the model")
    args = parser.parse_args()

    question = " ".join(args.question).strip()
    if not question:
        question = input("Question: ").strip()
    if not question:
        parser.error("question must not be empty")

    result = build_graph().invoke({"question": question})
    if "answer" not in result:
        raise RuntimeError("The LangGraph completed without producing an answer.")
    print(result["answer"])
