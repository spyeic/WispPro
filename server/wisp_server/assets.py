"""Content-addressed PNG storage. Asset id = first 32 hex chars of SHA-256 of the PNG bytes."""
from __future__ import annotations

import hashlib
import os
import re
from pathlib import Path

ASSET_ID = re.compile(r"^[0-9a-f]{32}$")


def asset_id_for(png: bytes) -> str:
    return hashlib.sha256(png).hexdigest()[:32]


class AssetStore:
    def __init__(self, directory: Path):
        self.dir = Path(directory)
        self.dir.mkdir(parents=True, exist_ok=True)

    def path(self, asset_id: str) -> Path:
        if not ASSET_ID.match(asset_id):
            raise ValueError("bad asset id")
        return self.dir / f"{asset_id}.png"

    def put(self, png: bytes) -> str:
        aid = asset_id_for(png)
        target = self.path(aid)
        if not target.exists():
            tmp = target.with_suffix(f".tmp{os.getpid()}")
            tmp.write_bytes(png)
            os.replace(tmp, target)
        return aid

    def get(self, asset_id: str) -> bytes | None:
        try:
            return self.path(asset_id).read_bytes()
        except (FileNotFoundError, ValueError):
            return None

    def delete(self, asset_id: str) -> None:
        try:
            self.path(asset_id).unlink()
        except (FileNotFoundError, ValueError):
            pass

    def ids(self) -> set[str]:
        return {p.stem for p in self.dir.glob("*.png") if ASSET_ID.match(p.stem)}
