import unittest
from unittest.mock import patch

from langchain_core.language_models.fake_chat_models import FakeListChatModel

from ha.chain import build_chain
from ha.graph import build_graph


class LangGraphIntegrationTests(unittest.TestCase):
    def test_chain_runs_through_graph_without_ollama(self) -> None:
        graph = build_graph(build_chain(FakeListChatModel(responses=["Hello there."])))

        with patch.dict("os.environ", {"TELEGRAM_AUTO_SEND": "false"}):
            result = graph.invoke({"question": "Say hello."})

        self.assertEqual(result["question"], "Say hello.")
        self.assertEqual(result.get("answer"), "Hello there.")


if __name__ == "__main__":
    unittest.main()
