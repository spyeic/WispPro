"""Configuration validation and the pairing-key command."""
from __future__ import annotations

import os
import stat

import pytest
from conftest import KEY, make_config

from wisp_server.__main__ import main
from wisp_server.config import SERVER_DIR, Config, ConfigError, describe


@pytest.mark.parametrize("env", [
    {},
    {"PAIRING_KEY": ""},
    {"PAIRING_KEY": "short"},
    {"PAIRING_KEY": "your_pairing_key_here_please_change"},
    {"PAIRING_KEY": KEY, "INFERENCE_MODE": "cloud"},
    {"PAIRING_KEY": KEY, "INFERENCE_MODE": "local_model"},           # LOCAL_MODEL missing
    {"PAIRING_KEY": KEY, "LOCAL_PROVIDER": "vllm"},
    {"PAIRING_KEY": KEY, "MAX_IMAGES": "0"},
    {"PAIRING_KEY": KEY, "PORT": "abc"},
    {"PAIRING_KEY": KEY, "FAKE_FAILURE": "explode"},
    {"PAIRING_KEY": KEY, "CODEX_REASONING_EFFORT": "ultra"},
])
def test_invalid_config_refuses_to_start(env):
    with pytest.raises(ConfigError):
        Config.from_env(env)


def test_key_never_printed(tmp_path):
    c = make_config(tmp_path)
    assert KEY not in repr(c) and KEY not in describe(c)


def test_defaults(tmp_path):
    c = Config.from_env({"PAIRING_KEY": KEY})
    assert c.inference_mode == "codex_chatgpt" and c.data_leaves_lan is True and c.port == 8787
    assert c.public_limits() == {"max_images": 8, "max_image_bytes": 10485760, "max_image_pixels": 40000000,
                                 "max_text_chars": 4000, "task_timeout_seconds": 300}
    assert c.data_dir == SERVER_DIR / "data"


def test_serve_refuses_without_key(monkeypatch, capsys):
    monkeypatch.setenv("PAIRING_KEY", "")
    monkeypatch.setattr("wisp_server.config.load_dotenv_file", lambda *a, **k: None)
    assert main(["serve"]) == 2
    assert "PAIRING_KEY" in capsys.readouterr().err


def test_gen_key_write(tmp_path, capsys):
    env_file = tmp_path / ".env"
    assert main(["gen-key", "--write", "--env-file", str(env_file)]) == 0
    text = env_file.read_text()
    key = [line.split("=", 1)[1] for line in text.splitlines() if line.startswith("PAIRING_KEY=")][0]
    assert len(key) >= 40
    assert "INFERENCE_MODE=codex_chatgpt" in text          # copied from .env.example
    assert stat.S_IMODE(os.stat(env_file).st_mode) == 0o600
    assert main(["gen-key", "--write", "--env-file", str(env_file)]) == 1   # refuses to overwrite
    assert main(["gen-key", "--write", "--force", "--env-file", str(env_file)]) == 0
    assert key not in env_file.read_text()
    Config.from_env({"PAIRING_KEY": key})


def test_gen_key_print_only(capsys):
    assert main(["gen-key"]) == 0
    assert len(capsys.readouterr().out.strip()) >= 40


def test_env_example_lists_every_setting():
    text = (SERVER_DIR / ".env.example").read_text()
    names = {line.split("=", 1)[0] for line in text.splitlines() if "=" in line and not line.startswith("#")}
    import inspect
    import re

    from wisp_server import config as cfg

    used = set(re.findall(r'_(?:str|int|float|bool)\(env, "([A-Z_]+)"', inspect.getsource(cfg)))
    assert used <= names, used - names
    pk = [line for line in text.splitlines() if line.startswith("PAIRING_KEY=")]
    assert pk == ["PAIRING_KEY="], "no real values in the example"
