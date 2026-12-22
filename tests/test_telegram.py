import os
import unittest
from unittest.mock import Mock, patch

import httpx

from ha.telegram import send_telegram_result


class TelegramTests(unittest.TestCase):
    @patch("ha.telegram.httpx.post")
    def test_sends_result_to_configured_chat(self, post: Mock) -> None:
        response = Mock()
        response.json.return_value = {"ok": True}
        post.return_value = response

        with patch.dict(
            os.environ,
            {
                "TELEGRAM_AUTO_SEND": "true",
                "TELEGRAM_BOT_TOKEN": "test-token",
                "TELEGRAM_CHAT_ID": "12345",
            },
        ):
            send_telegram_result("The living room light is on.")

        post.assert_called_once_with(
            "https://api.telegram.org/bottest-token/sendMessage",
            json={"chat_id": "12345", "text": "The living room light is on."},
            timeout=10,
        )
        response.raise_for_status.assert_called_once_with()

    @patch("ha.telegram.httpx.post")
    def test_request_error_does_not_expose_bot_token(self, post: Mock) -> None:
        token = "secret-token"
        request = httpx.Request(
            "POST",
            f"https://api.telegram.org/bot{token}/sendMessage",
        )
        post.side_effect = httpx.ConnectError("Connection failed", request=request)

        with (
            patch.dict(
                os.environ,
                {
                    "TELEGRAM_AUTO_SEND": "true",
                    "TELEGRAM_BOT_TOKEN": token,
                    "TELEGRAM_CHAT_ID": "12345",
                },
            ),
            self.assertRaisesRegex(RuntimeError, "ConnectError") as error,
        ):
            send_telegram_result("A result.")

        self.assertNotIn(token, str(error.exception))

    @patch("ha.telegram.httpx.post")
    def test_does_not_send_when_automatic_delivery_is_disabled(
        self, post: Mock
    ) -> None:
        with patch.dict(os.environ, {"TELEGRAM_AUTO_SEND": "false"}):
            send_telegram_result("A result.")

        post.assert_not_called()


if __name__ == "__main__":
    unittest.main()
