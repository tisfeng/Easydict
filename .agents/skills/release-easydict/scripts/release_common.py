#!/usr/bin/env python3
"""Shared atomic I/O, hashing, env parsing, and Sparkle XML serialization helpers."""

from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import io
import json
import os
from pathlib import Path
import shlex
import tempfile
from typing import Any
import xml.etree.ElementTree as ET


def now_iso8601(*, drop_microseconds: bool = False, z_suffix: bool = True) -> str:
    """Return current UTC timestamp in ISO-8601 format."""
    current = datetime.now(timezone.utc)
    if drop_microseconds:
        current = current.replace(microsecond=0)
    rendered = current.isoformat()
    if z_suffix:
        return rendered.replace("+00:00", "Z")
    return rendered


def sha256_text(value: str) -> str:
    """Return SHA-256 hex digest of UTF-8 text."""
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def file_sha256(path: Path, chunk_size: int = 65536) -> str:
    """Return SHA-256 hex digest of a file streamed in fixed chunks."""
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(chunk_size)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def atomic_write_bytes(path: Path, data: bytes, *, fsync: bool = False) -> None:
    """Atomically write raw bytes to a file via a same-directory temp file."""
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, tmp_name = tempfile.mkstemp(
        prefix=f".{path.name}.", dir=path.parent, text=False
    )
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(data)
            if fsync:
                handle.flush()
                os.fsync(handle.fileno())
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except FileNotFoundError:
            pass
        raise


def atomic_write_text(
    path: Path, contents: str, *, encoding: str = "utf-8", fsync: bool = False
) -> None:
    """Atomically write UTF-8 text via a same-directory temp file."""
    atomic_write_bytes(path, contents.encode(encoding), fsync=fsync)


def atomic_write_json(
    path: Path,
    payload: dict[str, Any],
    *,
    sort_keys: bool = True,
    fsync: bool = False,
) -> None:
    """Atomically write a JSON object with sorted keys and trailing newline."""
    rendered = (
        json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=sort_keys) + "\n"
    )
    atomic_write_text(path, rendered, fsync=fsync)


def atomic_write_env(path: Path, pairs: dict[str, str]) -> None:
    """Atomically write shell-quoted KEY=VALUE pairs."""
    lines = [f"{key}={shlex.quote(value)}\n" for key, value in pairs.items()]
    atomic_write_text(path, "".join(lines))


def read_json_object(
    path: Path,
    *,
    error_type: type[Exception] = ValueError,
    catch_value_error: bool = False,
) -> dict[str, Any]:
    """Read a JSON object from disk, wrapping read/parse errors in error_type."""
    caught: tuple[type[BaseException], ...] = (
        (OSError, ValueError) if catch_value_error else (OSError, json.JSONDecodeError)
    )
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except caught as error:
        raise error_type(f"cannot read JSON file: {path}: {error}") from error
    if not isinstance(payload, dict):
        raise error_type(f"expected a JSON object: {path}")
    return payload


def optional_json_object(path: Path) -> dict[str, Any] | None:
    """Return parsed JSON object if readable and valid, otherwise None."""
    if not path.is_file():
        return None
    try:
        return read_json_object(path, catch_value_error=True)
    except ValueError:
        return None


def read_env_file(
    path: Path,
    *,
    ignore_invalid_lines: bool = False,
    error_type: type[Exception] | None = None,
) -> dict[str, str]:
    """Read KEY=VALUE shell-quoted env file into a dict."""
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError as error:
        if error_type is not None:
            raise error_type(f"cannot read {path}: {error}") from error
        raise
    for line in lines:
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, raw = line.split("=", 1)
        try:
            parsed = shlex.split(raw)
        except ValueError as error:
            if ignore_invalid_lines:
                continue
            if error_type is not None:
                raise error_type(f"invalid env entry in {path}: {error}") from error
            raise
        values[key] = parsed[0] if parsed else ""
    return values


def serialize_appcast(tree: ET.ElementTree) -> bytes:
    """Serialize an appcast XML tree with Sparkle indentation and XML header."""
    ET.indent(tree, space="    ")
    buffer = io.BytesIO()
    tree.write(
        buffer,
        encoding="UTF-8",
        xml_declaration=True,
        short_empty_elements=True,
    )
    contents = buffer.getvalue().decode("UTF-8")
    _, separator, body = contents.partition("\n")
    if not separator:
        body = contents
    declaration = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
    return (declaration + body).encode("UTF-8")
