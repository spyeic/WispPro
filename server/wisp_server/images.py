"""Validate uploaded image bytes by decoding them, then strip metadata and normalise orientation."""
from __future__ import annotations

import io
import warnings
from dataclasses import dataclass

from PIL import Image, ImageOps, UnidentifiedImageError

from .errors import RequestError

ALLOWED_TYPES = {"image/jpeg": "JPEG", "image/jpg": "JPEG", "image/png": "PNG"}


@dataclass(frozen=True)
class NormalizedImage:
    data: bytes
    ext: str  # "jpg" or "png"
    width: int
    height: int


def check_declared_type(content_type: str | None) -> None:
    ct = (content_type or "").split(";")[0].strip().lower()
    if ct not in ALLOWED_TYPES:
        raise RequestError(415, "unsupported_image_type", "Images must be JPEG or PNG.")


def normalize(data: bytes, *, max_bytes: int, max_pixels: int) -> NormalizedImage:
    """Decode with Pillow (bomb-guarded), apply EXIF orientation, re-encode without metadata."""
    if not data:
        raise RequestError(415, "unsupported_image_type", "An image part is empty.")
    if len(data) > max_bytes:
        raise RequestError(413, "image_too_large", f"Each image must be at most {max_bytes} bytes.")
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("error", Image.DecompressionBombWarning)
            with Image.open(io.BytesIO(data)) as probe:
                fmt = probe.format
                if fmt not in ("JPEG", "PNG"):
                    raise RequestError(415, "unsupported_image_type", "Images must be JPEG or PNG.")
                w, h = probe.size
                # Checked from the header before any pixel data is decoded.
                if w <= 0 or h <= 0 or w * h > max_pixels:
                    raise RequestError(413, "image_too_many_pixels",
                                       f"Each image must have at most {max_pixels} pixels.")
                probe.verify()
            # Pillow's own bomb check (DecompressionBombWarning, raised as an error above) is a
            # second guard; the header check already capped the pixel count.
            with Image.open(io.BytesIO(data)) as img:
                img.load()
                img = ImageOps.exif_transpose(img)
                if fmt == "JPEG":
                    if img.mode not in ("RGB", "L"):
                        img = img.convert("RGB")
                    out = io.BytesIO()
                    img.save(out, format="JPEG", quality=92, optimize=True)  # no exif/icc/comments
                    ext = "jpg"
                else:
                    if img.mode not in ("RGB", "RGBA", "L", "LA"):
                        img = img.convert("RGBA")
                    out = io.BytesIO()
                    img.save(out, format="PNG", optimize=False)  # no text chunks / exif
                    ext = "png"
                size = img.size
    except RequestError:
        raise
    except (Image.DecompressionBombError, Image.DecompressionBombWarning):
        raise RequestError(413, "image_too_many_pixels", f"Each image must have at most {max_pixels} pixels.") from None
    except (UnidentifiedImageError, OSError, SyntaxError, ValueError, EOFError):
        raise RequestError(415, "unsupported_image_type", "An image could not be decoded as JPEG or PNG.") from None
    return NormalizedImage(out.getvalue(), ext, size[0], size[1])
