"""Command line: serve | gen-key [--write] | check | regen-fixtures."""
from __future__ import annotations

import argparse
import asyncio
import logging
import os
import re
import secrets
import socket
import stat
import sys
from pathlib import Path

from .config import SERVER_DIR, Config, ConfigError


def setup_logging(level: str) -> None:
    logging.basicConfig(level=getattr(logging, level, logging.INFO),
                        format="%(asctime)s %(levelname)s %(name)s %(message)s")
    # The access log would record paths and client addresses; the contract allows only
    # task id, status, duration and error type in logs.
    logging.getLogger("aiohttp.access").disabled = True


def lan_addresses() -> list[str]:
    addrs = set()
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            addrs.add(info[4][0])
    except OSError:
        pass
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.0.2.1", 9))  # no packet is sent for UDP connect
        addrs.add(s.getsockname()[0])
        s.close()
    except OSError:
        pass
    return sorted(a for a in addrs if not a.startswith("127."))


def cmd_serve(args) -> int:
    from aiohttp import web

    from .app import create_app

    try:
        config = Config.from_env()
    except ConfigError as e:
        print(f"Configuration error: {e}", file=sys.stderr)
        return 2
    if args.host:
        config = config.with_overrides(host=args.host)
    if args.port:
        config = config.with_overrides(port=args.port)
    setup_logging(config.log_level)
    log = logging.getLogger("wisp")
    log.info("starting service=wisp mode=%s model=%s data_leaves_lan=%s host=%s port=%d",
             config.inference_mode, config.model_name, config.data_leaves_lan, config.host, config.port)
    if config.inference_mode == "codex_chatgpt":
        log.info("codex_chatgpt mode: questions and images are sent to the cloud model through the Codex CLI")
    for addr in lan_addresses():
        log.info("reachable on the LAN at http://%s:%d", addr, config.port)
    app = create_app(config)
    web.run_app(app, host=config.host, port=config.port, access_log=None, print=None,
                shutdown_timeout=5)
    return 0


def cmd_gen_key(args) -> int:
    key = secrets.token_urlsafe(32)
    if not args.write:
        print(key)
        return 0
    env_path = Path(args.env_file) if args.env_file else SERVER_DIR / ".env"
    if env_path.exists():
        text = env_path.read_text(encoding="utf-8")
    else:
        example = SERVER_DIR / ".env.example"
        text = example.read_text(encoding="utf-8") if example.exists() else ""
    m = re.search(r"^PAIRING_KEY=(.*)$", text, flags=re.M)
    if m and m.group(1).strip() and not args.force:
        print(f"{env_path} already has a PAIRING_KEY. Use --force to replace it.", file=sys.stderr)
        return 1
    if m:
        text = text[:m.start()] + f"PAIRING_KEY={key}" + text[m.end():]
    else:
        text = (text.rstrip("\n") + "\n" if text else "") + f"PAIRING_KEY={key}\n"
    fd = os.open(env_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(env_path, stat.S_IRUSR | stat.S_IWUSR)
    print(f"Wrote a new PAIRING_KEY to {env_path} (mode 600). Enter this key in the iPhone app:")
    print(key)
    return 0


def cmd_check(args) -> int:
    from .runners import make_runner

    try:
        config = Config.from_env()
    except ConfigError as e:
        print(f"Configuration error: {e}", file=sys.stderr)
        return 2
    print(f"mode={config.inference_mode} model={config.model_name} data_leaves_lan={config.data_leaves_lan}")
    print(f"codex_path={config.codex_path} data_dir={config.data_dir}")
    config.data_dir.mkdir(parents=True, exist_ok=True)
    (config.data_dir / "tmp").mkdir(exist_ok=True)

    async def go():
        runner = make_runner(config)
        if config.inference_mode == "local_model" and args.probe:
            try:
                result = await runner.probe()
                print(f"probe single_image={result.single_ok} multi_image={result.multi_ok}")
            except Exception as e:  # noqa: BLE001
                print(f"probe failed: {getattr(e, 'code', type(e).__name__)}: {getattr(e, 'message', '')}")
        return await runner.readiness()

    err = asyncio.run(go())
    if err is None:
        print("runner ready")
        return 0
    print(f"runner not ready: {err.code}: {err.message}")
    return 1


def cmd_regen_fixtures(args) -> int:
    from .fixtures import write_fixtures

    out = write_fixtures(args.out) if args.out else write_fixtures()
    print(f"fixtures written to {out}")
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(prog="python -m wisp_server")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("serve", help="run the HTTP service")
    p.add_argument("--host")
    p.add_argument("--port", type=int)
    p.set_defaults(fn=cmd_serve)
    p = sub.add_parser("gen-key", help="generate a pairing key")
    p.add_argument("--write", action="store_true", help="store it as PAIRING_KEY in server/.env")
    p.add_argument("--force", action="store_true", help="replace an existing key")
    p.add_argument("--env-file", help=argparse.SUPPRESS)
    p.set_defaults(fn=cmd_gen_key)
    p = sub.add_parser("check", help="validate configuration and runner readiness")
    p.add_argument("--probe", action="store_true", help="local_model: run the image probes now")
    p.set_defaults(fn=cmd_check)
    p = sub.add_parser("regen-fixtures", help="rewrite shared/fixtures from the fake sample")
    p.add_argument("--out")
    p.set_defaults(fn=cmd_regen_fixtures)
    args = parser.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
