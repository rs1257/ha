import unittest
from unittest.mock import MagicMock, patch

import httpx
from fastapi.testclient import TestClient
from langchain_core.messages import HumanMessage

from ha.api import app


class AssistantApiTests(unittest.TestCase):
    def setUp(self) -> None:
        self.client = TestClient(app)

    def test_health_endpoint(self) -> None:
        response = self.client.get("/health")

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {"status": "ok"})

    @patch.dict(
        "os.environ",
        {
            "OLLAMA_BASE_URL": "http://localhost:11434",
            "OLLAMA_MODEL": "llama3.2",
        },
    )
    @patch("ha.api.httpx.get")
    def test_readiness_endpoint_checks_configured_model(self, get: MagicMock) -> None:
        get.return_value.json.return_value = {"models": [{"name": "llama3.2:latest"}]}

        response = self.client.get("/ready")

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {"status": "ready"})
        get.assert_called_once_with("http://localhost:11434/api/tags", timeout=2.0)

    @patch("ha.api.httpx.get", side_effect=httpx.ConnectError("connection refused"))
    def test_readiness_endpoint_is_unavailable_without_ollama(
        self, get: MagicMock
    ) -> None:
        response = self.client.get("/ready")

        self.assertEqual(response.status_code, 503)
        self.assertEqual(response.json()["detail"], "Ollama is unavailable.")
        get.assert_called_once()

    @patch.dict(
        "os.environ",
        {
            "OLLAMA_BASE_URL": "http://localhost:11434",
            "OLLAMA_MODEL": "llama3.2",
        },
    )
    @patch("ha.api.httpx.get")
    def test_readiness_endpoint_is_unavailable_without_model(
        self, get: MagicMock
    ) -> None:
        get.return_value.json.return_value = {"models": []}

        response = self.client.get("/ready")

        self.assertEqual(response.status_code, 503)
        self.assertIn("llama3.2", response.json()["detail"])

    @patch("ha.api.chatbot.invoke", return_value={"answer": "Hello."})
    def test_chatbot_endpoint_returns_graph_answer(self, invoke: MagicMock) -> None:
        response = self.client.post("/chatbot", json={"question": "Say hello."})

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {"answer": "Hello."})
        invoke.assert_called_once_with({"question": "Say hello."})

    @patch(
        "ha.api.home_assistant_agent.invoke",
        return_value={"answer": "The light is on."},
    )
    def test_agent_endpoint_returns_graph_answer(self, invoke: MagicMock) -> None:
        response = self.client.post(
            "/agent",
            json={"question": "Is the living room light on?"},
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {"answer": "The light is on."})
        invoke.assert_called_once_with(
            {"messages": [HumanMessage(content="Is the living room light on?")]}
        )

    def test_blank_question_is_rejected(self) -> None:
        response = self.client.post("/chatbot", json={"question": "  "})

        self.assertEqual(response.status_code, 422)


if __name__ == "__main__":
    unittest.main()
