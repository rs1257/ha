import os
import unittest
from unittest.mock import Mock, patch

from ha.agent import build_home_assistant_agent
from ha.home_assistant import get_entity_state


class HomeAssistantAgentTests(unittest.TestCase):
    def test_agent_graph_includes_a_tool_node(self) -> None:
        agent = build_home_assistant_agent()

        self.assertIn("agent", agent.get_graph().nodes)
        self.assertIn("notify_telegram", agent.get_graph().nodes)

    @patch("ha.home_assistant.httpx.get")
    def test_state_tool_only_reads_the_requested_entity(self, get: Mock) -> None:
        response = Mock()
        response.json.return_value = {
            "entity_id": "sensor.living_room_temperature",
            "state": "20.5",
            "last_changed": "2026-12-19T20:00:00+00:00",
            "attributes": {
                "friendly_name": "Living Room Temperature",
                "unit_of_measurement": "°C",
            },
        }
        get.return_value = response

        with patch.dict(
            os.environ,
            {
                "HOME_ASSISTANT_URL": "http://ha.local:8123",
                "HOME_ASSISTANT_TOKEN": "test-token",
            },
        ):
            result = get_entity_state.invoke(
                {"entity_id": "sensor.living_room_temperature"}
            )

        get.assert_called_once_with(
            "http://ha.local:8123/api/states/sensor.living_room_temperature",
            headers={"Authorization": "Bearer test-token"},
            timeout=10,
        )
        response.raise_for_status.assert_called_once_with()
        self.assertEqual(result["state"], "20.5")
        self.assertEqual(result["unit_of_measurement"], "°C")


if __name__ == "__main__":
    unittest.main()
