"""Validated configuration from the environment and server/.env.

Real environment variables win over .env, so `INFERENCE_MODE=fake python -m wisp_server serve`
works without editing the file. Secrets never appear in repr or error messages.
"""
from __future__ import annotations

import os
import shutil
import socket
from dataclasses import dataclass, field, fields, replace
from pathlib import Path

SERVER_DIR = Path(__file__).resolve().parent.parent
MODES = ("codex_chatgpt", "local_model", "fake")
LOCAL_PROVIDERS = ("ollama", "lmstudio")
EFFORTS = ("", "minimal", "low", "medium", "high", "xhigh")
MIN_KEY_LENGTH = 24


class ConfigError(ValueError):
    pass


def load_dotenv_file(path: Path | None = None) -> None:
    from dotenv import load_dotenv

    load_dotenv(path or SERVER_DIR / ".env", override=False)


def _str(env, name: str, default: str = "") -> str:
    return env.get(name, default).strip()


def _int(env, name: str, default: int, lo: int, hi: int) -> int:
    raw = env.get(name, "").strip()
    if not raw:
        return default
    try:
        value = int(raw)
    except ValueError:
        raise ConfigError(f"{name} must be an integer.") from None
    if not lo <= value <= hi:
        raise ConfigError(f"{name} must be between {lo} and {hi}.")
    return value


def _float(env, name: str, default: float, lo: float, hi: float) -> float:
    raw = env.get(name, "").strip()
    if not raw:
        return default
    try:
        value = float(raw)
    except ValueError:
        raise ConfigError(f"{name} must be a number.") from None
    if not lo <= value <= hi:
        raise ConfigError(f"{name} must be between {lo} and {hi}.")
    return value


def _bool(env, name: str, default: bool) -> bool:
    raw = env.get(name, "").strip().lower()
    if not raw:
        return default
    if raw in {"1", "true", "yes", "on"}:
        return True
    if raw in {"0", "false", "no", "off"}:
        return False
    raise ConfigError(f"{name} must be true or false.")


def default_server_name() -> str:
    name = socket.gethostname()
    return name[:-6] if name.endswith(".local") else name


def resolve_codex_path(value: str) -> str:
    """Absolute path if found; otherwise the configured value (reported as cli_not_found later)."""
    if os.sep in value:
        return str(Path(value).expanduser())
    found = shutil.which(value)
    if found:
        return found
    fallback = Path.home() / ".local" / "bin" / value
    return str(fallback) if fallback.exists() else value


@dataclass(frozen=True)
class Config:
    pairing_key: str = field(repr=False)
    host: str = "0.0.0.0"
    port: int = 8787
    server_name: str = "wisp-mac"
    data_dir: Path = SERVER_DIR / "data"
    inference_mode: str = "codex_chatgpt"
    default_language: str = "en"
    # Codex CLI
    codex_path: str = "codex"
    codex_model: str = ""
    codex_reasoning_effort: str = "high"
    codex_use_user_config: bool = False
    # Local model (Codex --oss)
    local_provider: str = "ollama"
    local_model: str = ""
    ollama_base_url: str = "http://127.0.0.1:11434"
    lmstudio_base_url: str = "http://127.0.0.1:1234"
    local_probe_timeout_seconds: int = 180
    # Execution
    task_timeout_seconds: int = 300
    max_concurrent_tasks: int = 1
    max_queued_tasks: int = 20
    # Request limits
    max_images: int = 8
    max_image_bytes: int = 10 * 1024 * 1024
    max_image_pixels: int = 40_000_000
    max_text_chars: int = 4000
    # Conversation context
    context_max_turns: int = 5
    context_max_chars: int = 48_000
    context_max_age_seconds: int = 86_400
    context_max_images: int = 4
    context_max_image_bytes: int = 20 * 1024 * 1024
    image_retention_seconds: int = 86_400
    # Retention
    task_retention_days: int = 30
    max_stored_tasks: int = 1000
    cleanup_interval_seconds: int = 600
    # Fake runner
    fake_delay_seconds: float = 2.0
    fake_failure: str = ""
    log_level: str = "INFO"

    @property
    def model_name(self) -> str:
        if self.inference_mode == "fake":
            return "fake-sample"
        if self.inference_mode == "local_model":
            return self.local_model or "local-model"
        return self.codex_model or "codex-default"

    @property
    def data_leaves_lan(self) -> bool:
        return self.inference_mode == "codex_chatgpt"

    @property
    def db_path(self) -> Path:
        return self.data_dir / "wisp.sqlite3"

    def with_overrides(self, **kwargs) -> "Config":
        return replace(self, **kwargs)

    def public_limits(self) -> dict:
        return {
            "max_images": self.max_images,
            "max_image_bytes": self.max_image_bytes,
            "max_image_pixels": self.max_image_pixels,
            "max_text_chars": self.max_text_chars,
            "task_timeout_seconds": self.task_timeout_seconds,
        }

    @classmethod
    def from_env(cls, env=None, *, load_file: bool = True) -> "Config":
        if env is None:
            if load_file:
                load_dotenv_file()
            env = os.environ
        key = _str(env, "PAIRING_KEY")
        if not key or key.startswith("your_") or key.startswith("change"):
            raise ConfigError(
                "PAIRING_KEY is not set. Run `.venv/bin/python -m wisp_server gen-key --write` first."
            )
        if len(key) < MIN_KEY_LENGTH:
            raise ConfigError(f"PAIRING_KEY must be at least {MIN_KEY_LENGTH} characters.")
        mode = _str(env, "INFERENCE_MODE", "codex_chatgpt").lower()
        if mode not in MODES:
            raise ConfigError("INFERENCE_MODE must be codex_chatgpt, local_model or fake.")
        language = _str(env, "DEFAULT_LANGUAGE", "en").lower()
        if language not in {"en", "zh"}:
            raise ConfigError("DEFAULT_LANGUAGE must be en or zh.")
        effort = _str(env, "CODEX_REASONING_EFFORT", "high").lower()
        if effort not in EFFORTS:
            raise ConfigError("CODEX_REASONING_EFFORT must be minimal, low, medium, high, xhigh or empty.")
        provider = _str(env, "LOCAL_PROVIDER", "ollama").lower()
        if provider not in LOCAL_PROVIDERS:
            raise ConfigError("LOCAL_PROVIDER must be ollama or lmstudio.")
        local_model = _str(env, "LOCAL_MODEL")
        if mode == "local_model" and not local_model:
            raise ConfigError("LOCAL_MODEL must name a vision model when INFERENCE_MODE=local_model.")
        data_dir = Path(_str(env, "DATA_DIR") or SERVER_DIR / "data").expanduser()
        if not data_dir.is_absolute():
            data_dir = SERVER_DIR / data_dir
        fake_failure = _str(env, "FAKE_FAILURE").lower()
        from .errors import TASK_ERROR_CODES

        if fake_failure and fake_failure not in TASK_ERROR_CODES:
            raise ConfigError("FAKE_FAILURE must be empty or a task error code.")
        log_level = _str(env, "LOG_LEVEL", "INFO").upper()
        if log_level not in {"DEBUG", "INFO", "WARNING", "ERROR"}:
            raise ConfigError("LOG_LEVEL must be DEBUG, INFO, WARNING or ERROR.")
        return cls(
            pairing_key=key,
            host=_str(env, "HOST", "0.0.0.0") or "0.0.0.0",
            port=_int(env, "PORT", 8787, 1, 65535),
            server_name=_str(env, "SERVER_NAME") or default_server_name(),
            data_dir=data_dir,
            inference_mode=mode,
            default_language=language,
            codex_path=resolve_codex_path(_str(env, "CODEX_PATH", "codex") or "codex"),
            codex_model=_str(env, "CODEX_MODEL"),
            codex_reasoning_effort=effort,
            codex_use_user_config=_bool(env, "CODEX_USE_USER_CONFIG", False),
            local_provider=provider,
            local_model=local_model,
            ollama_base_url=_str(env, "OLLAMA_BASE_URL", "http://127.0.0.1:11434").rstrip("/"),
            lmstudio_base_url=_str(env, "LMSTUDIO_BASE_URL", "http://127.0.0.1:1234").rstrip("/"),
            local_probe_timeout_seconds=_int(env, "LOCAL_PROBE_TIMEOUT_SECONDS", 180, 10, 1800),
            task_timeout_seconds=_int(env, "TASK_TIMEOUT_SECONDS", 300, 10, 3600),
            max_concurrent_tasks=_int(env, "MAX_CONCURRENT_TASKS", 1, 1, 8),
            max_queued_tasks=_int(env, "MAX_QUEUED_TASKS", 20, 1, 500),
            max_images=_int(env, "MAX_IMAGES", 8, 1, 32),
            max_image_bytes=_int(env, "MAX_IMAGE_BYTES", 10 * 1024 * 1024, 1024, 50 * 1024 * 1024),
            max_image_pixels=_int(env, "MAX_IMAGE_PIXELS", 40_000_000, 10_000, 100_000_000),
            max_text_chars=_int(env, "MAX_TEXT_CHARS", 4000, 100, 20000),
            context_max_turns=_int(env, "CONTEXT_MAX_TURNS", 5, 0, 50),
            context_max_chars=_int(env, "CONTEXT_MAX_CHARS", 48_000, 1000, 200_000),
            context_max_age_seconds=_int(env, "CONTEXT_MAX_AGE_SECONDS", 86_400, 60, 30 * 86_400),
            context_max_images=_int(env, "CONTEXT_MAX_IMAGES", 4, 0, 16),
            context_max_image_bytes=_int(env, "CONTEXT_MAX_IMAGE_BYTES", 20 * 1024 * 1024, 0, 200 * 1024 * 1024),
            image_retention_seconds=_int(env, "IMAGE_RETENTION_SECONDS", 86_400, 60, 30 * 86_400),
            task_retention_days=_int(env, "TASK_RETENTION_DAYS", 30, 1, 3650),
            max_stored_tasks=_int(env, "MAX_STORED_TASKS", 1000, 10, 100_000),
            cleanup_interval_seconds=_int(env, "CLEANUP_INTERVAL_SECONDS", 600, 5, 86_400),
            fake_delay_seconds=_float(env, "FAKE_DELAY_SECONDS", 2.0, 0.0, 600.0),
            fake_failure=fake_failure,
            log_level=log_level,
        )


def describe(config: Config) -> str:
    """Startup summary without secrets."""
    hidden = {"pairing_key"}
    parts = [f"{f.name}={getattr(config, f.name)}" for f in fields(config) if f.name not in hidden]
    return " ".join(parts)
