"""Task error codes from shared/contract.md and the exception that carries them."""
from __future__ import annotations

TASK_ERROR_CODES = (
    "cli_not_found",
    "cli_not_logged_in",
    "cli_timeout",
    "cli_failed",
    "usage_limit",
    "invalid_model_output",
    "model_no_image_support",
    "model_multi_image_unsupported",
    "attachments_expired",
    "internal_error",
)

RETRYABLE = {
    "cli_not_found": False,
    "cli_not_logged_in": False,
    "cli_timeout": True,
    "cli_failed": True,
    "usage_limit": True,
    "invalid_model_output": True,
    "model_no_image_support": False,
    "model_multi_image_unsupported": False,
    "attachments_expired": False,
    "internal_error": True,
}

DEFAULT_MESSAGES = {
    "cli_not_found": "The Codex CLI was not found on the Mac. Install it or set CODEX_PATH.",
    "cli_not_logged_in": "The Codex CLI on the Mac is not logged in. Run `codex login` on the Mac.",
    "cli_timeout": "The solver did not finish within {timeout} s.",
    "cli_failed": "The solver exited with an error. Try again.",
    "usage_limit": "The model account has reached its usage limit. Try again later.",
    "invalid_model_output": "The model returned an answer that could not be read. Try again.",
    "model_no_image_support": "The configured local model cannot read images.",
    "model_multi_image_unsupported": "The configured local model cannot read several images in one question.",
    "attachments_expired": "The earlier images of this conversation have expired. Re-upload the images.",
    "internal_error": "The Mac service hit an internal error. Try again.",
}


class TaskError(Exception):
    """A failure that ends a task with a contract error code. Messages are safe to show."""

    def __init__(self, code: str, message: str | None = None, retryable: bool | None = None):
        if code not in TASK_ERROR_CODES:
            raise ValueError(f"unknown task error code {code}")
        self.code = code
        self.message = message or DEFAULT_MESSAGES[code]
        self.retryable = RETRYABLE[code] if retryable is None else retryable
        super().__init__(code)

    def to_json(self) -> dict:
        return {"code": self.code, "message": self.message, "retryable": self.retryable}


class RequestError(Exception):
    """A request-level HTTP error from the contract."""

    def __init__(self, status: int, code: str, message: str):
        self.status, self.code, self.message = status, code, message
        super().__init__(code)
