#!/usr/bin/env python3
"""Publish the current GNOME/Zorin desktop wallpaper for RustDesk iOS clients.

Reads org.gnome.desktop.background (picture-uri, picture-uri-dark) and
org.gnome.desktop.interface (color-scheme), renders the selected wallpaper
into ~/RustDeskWallpapers/wallpaper-<hash>.png (longest side 1280 px, at most
4 MiB) and atomically points ~/RustDeskWallpapers/current.json at it.

With --once a single publish is attempted; without arguments the script stays
resident, reacting to Gio.Settings changes plus a low-frequency poll of the
source file's mtime/size. If the wallpaper is cleared, missing or undecodable,
the previous valid publish is left untouched.
"""

from __future__ import annotations

import argparse
import ast
import fcntl
import hashlib
import json
import logging
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import unquote, urlsplit

LOG = logging.getLogger("ios-wallpaper-publish")

OUT_DIR_NAME = "RustDeskWallpapers"
MAX_SIDE = 1280
MAX_BYTES = 4 * 1024 * 1024
THUMBNAILER = "gdk-pixbuf-thumbnailer"
THUMBNAILER_TIMEOUT = 60
POLL_SECONDS = 5
DEBOUNCE_MS = 250
SHRINK_SIDES = (1280, 1152, 1024, 896, 768, 640, 512, 448, 384, 320, 256, 192, 128)
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

BACKGROUND_SCHEMA = "org.gnome.desktop.background"
INTERFACE_SCHEMA = "org.gnome.desktop.interface"


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(256 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def png_dimensions(path: Path) -> tuple[int, int]:
    with path.open("rb") as fh:
        header = fh.read(24)
    if len(header) < 24 or not header.startswith(PNG_SIGNATURE) or header[12:16] != b"IHDR":
        raise ValueError(f"{path} is not a PNG file")
    width, height = struct.unpack(">II", header[16:24])
    if width <= 0 or height <= 0:
        raise ValueError(f"{path} has invalid dimensions")
    return width, height


def _find_thumbnailer() -> str | None:
    found = shutil.which(THUMBNAILER)
    if found:
        return found
    for candidate in ("/usr/bin/gdk-pixbuf-thumbnailer", "/usr/local/bin/gdk-pixbuf-thumbnailer"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def _render_with_thumbnailer(source: Path, target: Path, max_side: int) -> None:
    binary = _find_thumbnailer()
    if binary is None:
        raise FileNotFoundError(THUMBNAILER)
    result = subprocess.run(
        [binary, "-s", str(max_side), str(source), str(target)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
        timeout=THUMBNAILER_TIMEOUT,
    )
    if result.returncode != 0:
        raise RuntimeError(f"{THUMBNAILER} exited with {result.returncode}: {result.stderr.strip()}")


def _render_with_pil(source: Path, target: Path, max_side: int) -> None:
    from PIL import Image, ImageOps

    with Image.open(source) as image:
        image = ImageOps.exif_transpose(image)
        image.load()
        width, height = image.size
        scale = max(max_side, 1) / max(width, height)
        new_size = (max(1, round(width * scale)), max(1, round(height * scale)))
        if new_size != image.size:
            image = image.resize(new_size, Image.LANCZOS)
        if image.mode not in ("RGB", "RGBA", "L", "LA", "P"):
            image = image.convert("RGBA" if "A" in image.getbands() else "RGB")
        image.save(target, format="PNG", optimize=True)


def _render_with_gdkpixbuf(source: Path, target: Path, max_side: int) -> None:
    import gi

    gi.require_version("GdkPixbuf", "2.0")
    from gi.repository import GdkPixbuf

    pixbuf = GdkPixbuf.Pixbuf.new_from_file(str(source))
    rotated = pixbuf.apply_embedded_orientation()
    if rotated is not None:
        pixbuf = rotated
    width, height = pixbuf.get_width(), pixbuf.get_height()
    scale = max(max_side, 1) / max(width, height)
    new_size = (max(1, round(width * scale)), max(1, round(height * scale)))
    if new_size != (width, height):
        scaled = pixbuf.scale_simple(new_size[0], new_size[1], GdkPixbuf.InterpType.BILINEAR)
        if scaled is None:
            raise RuntimeError("GdkPixbuf scale_simple failed")
        pixbuf = scaled
    if not pixbuf.savev(str(target), "png", [], []):
        raise RuntimeError(f"GdkPixbuf could not write {target}")


def render_image(source: Path, target: Path, max_side: int) -> None:
    errors: list[str] = []
    for name, renderer in (
        (THUMBNAILER, _render_with_thumbnailer),
        ("PIL", _render_with_pil),
        ("GdkPixbuf", _render_with_gdkpixbuf),
    ):
        try:
            renderer(source, target, max_side)
            png_dimensions(target)
            return
        except Exception as exc:
            errors.append(f"{name}: {exc}")
            target.unlink(missing_ok=True)
    raise RuntimeError("could not render wallpaper (" + "; ".join(errors) + ")")


def _reencode_png_pil(path: Path) -> bool:
    try:
        from PIL import Image
    except Exception:
        return False
    optimized = path.with_name(path.name + ".opt.png")
    try:
        with Image.open(path) as image:
            image.load()
            image.save(optimized, format="PNG", optimize=True, compress_level=9)
        os.replace(optimized, path)
        return True
    except Exception as exc:
        LOG.debug("PIL re-encode failed for %s: %s", path, exc)
        optimized.unlink(missing_ok=True)
        return False


def render_under_limit(source: Path, target: Path) -> tuple[int, int]:
    last_size = 0
    for max_side in SHRINK_SIDES:
        render_image(source, target, max_side)
        size = target.stat().st_size
        if size <= MAX_BYTES:
            return png_dimensions(target)
        last_size = size
        if _reencode_png_pil(target):
            size = target.stat().st_size
            if size <= MAX_BYTES:
                return png_dimensions(target)
            last_size = size
        LOG.debug("PNG at %d px is %.2f MiB; trying a smaller size", max_side, size / (1024 * 1024))
    raise RuntimeError(f"could not fit wallpaper PNG into {MAX_BYTES} bytes (last was {last_size})")


def choose_source_uri(state: dict) -> str:
    light = (state.get("picture_uri") or "").strip()
    dark = (state.get("picture_uri_dark") or "").strip()
    scheme = (state.get("color_scheme") or "").strip()
    if scheme == "prefer-dark":
        return dark or light
    return light or dark


def uri_to_path(uri: str) -> Path | None:
    if not uri:
        return None
    if uri.startswith("/"):
        return Path(uri)
    parts = urlsplit(uri)
    if parts.scheme != "file" or parts.netloc not in ("", "localhost"):
        return None
    path = unquote(parts.path)
    if not path.startswith("/"):
        return None
    return Path(path)


def _load_gio():
    try:
        import gi

        gi.require_version("Gio", "2.0")
        from gi.repository import Gio

        return Gio
    except Exception as exc:
        LOG.debug("Gio unavailable: %s", exc)
        return None


def _state_from_gio(settings) -> dict:
    background, interface = settings
    return {
        "picture_uri": background.get_string("picture-uri") or "",
        "picture_uri_dark": background.get_string("picture-uri-dark") or "",
        "color_scheme": interface.get_string("color-scheme") or "",
    }


def _gsettings_get_cli(schema: str, key: str) -> str:
    result = subprocess.run(
        ["gsettings", "get", schema, key],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=10,
        check=True,
    )
    raw = result.stdout.strip()
    if raw.startswith("@s "):
        raw = raw[3:].strip()
    if raw[:1] in ("'", '"'):
        try:
            value = ast.literal_eval(raw)
        except (SyntaxError, ValueError):
            return ""
        return value if isinstance(value, str) else ""
    return raw


def read_desktop_state() -> dict:
    gio = _load_gio()
    if gio is not None:
        try:
            return _state_from_gio(
                (gio.Settings.new(BACKGROUND_SCHEMA), gio.Settings.new(INTERFACE_SCHEMA))
            )
        except Exception as exc:
            LOG.warning("Gio.Settings failed (%s); falling back to gsettings", exc)
    return {
        "picture_uri": _gsettings_get_cli(BACKGROUND_SCHEMA, "picture-uri"),
        "picture_uri_dark": _gsettings_get_cli(BACKGROUND_SCHEMA, "picture-uri-dark"),
        "color_scheme": _gsettings_get_cli(INTERFACE_SCHEMA, "color-scheme"),
    }


def _fsync_dir(path: Path) -> None:
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass
    finally:
        os.close(fd)


class Publisher:
    def __init__(self, out_dir: Path) -> None:
        self.out_dir = out_dir
        self.current_json = out_dir / "current.json"
        self._last_key: tuple | None = None
        self._last_note: str | None = None

    def _note(self, message: str) -> None:
        if message != self._last_note:
            LOG.info(message)
            self._last_note = message

    def poll(self, state: dict) -> bool:
        uri = choose_source_uri(state)
        source = uri_to_path(uri)
        scheme = (state.get("color_scheme") or "").strip()
        if source is None:
            self._note("no local file:// wallpaper is set; keeping the previous publish")
            return False
        try:
            info = source.stat()
        except OSError as exc:
            self._note(
                f"wallpaper source {source} is unavailable ({exc.strerror or exc}); "
                "keeping the previous publish"
            )
            return False
        if not source.is_file():
            self._note(f"wallpaper source {source} is not a regular file; keeping the previous publish")
            return False
        key = (str(source), info.st_mtime_ns, info.st_size, scheme)
        if key == self._last_key:
            return False
        self._last_note = None
        result = self.publish(source, uri, scheme)
        self._last_key = key
        return result

    def publish(self, source: Path, source_uri: str, color_scheme: str) -> bool:
        self.out_dir.mkdir(parents=True, exist_ok=True)
        with (self.out_dir / ".publish.lock").open("a") as lock_fh:
            fcntl.flock(lock_fh, fcntl.LOCK_EX)
            try:
                return self._publish_locked(source, source_uri, color_scheme)
            finally:
                fcntl.flock(lock_fh, fcntl.LOCK_UN)

    def _publish_locked(self, source: Path, source_uri: str, color_scheme: str) -> bool:
        tmp_png = self.out_dir / f".wallpaper-tmp-{os.getpid()}-{time.time_ns()}.png"
        try:
            width, height = render_under_limit(source, tmp_png)
            digest = sha256_file(tmp_png)
            version = digest[:12]
            filename = f"wallpaper-{version}.png"
            final_path = self.out_dir / filename
            os.chmod(tmp_png, 0o644)
            os.replace(tmp_png, final_path)
            _fsync_dir(self.out_dir)

            previous = self._read_current()
            previous_file = previous.get("file") if isinstance(previous, dict) else None
            if previous and previous.get("version") == version and previous.get("file") == filename:
                LOG.info("wallpaper unchanged (%s)", version)
                self._cleanup_versions({filename, previous_file})
                return False

            meta = {
                "version": version,
                "file": filename,
                "path": str(final_path),
                "width": width,
                "height": height,
                "bytes": final_path.stat().st_size,
                "sha256": digest,
                "mime": "image/png",
                "updated_at": utc_now(),
                "source_uri": source_uri,
                "source_path": str(source),
                "color_scheme": color_scheme,
            }
            self._write_current(meta)
            self._cleanup_versions({filename, previous_file})
            LOG.info(
                "published wallpaper %s (%dx%d, %d bytes) from %s",
                version,
                width,
                height,
                meta["bytes"],
                source,
            )
            return True
        finally:
            tmp_png.unlink(missing_ok=True)

    def _read_current(self) -> dict | None:
        try:
            with self.current_json.open("r", encoding="utf-8") as fh:
                data = json.load(fh)
        except FileNotFoundError:
            return None
        except (OSError, ValueError) as exc:
            LOG.warning("ignoring unreadable %s: %s", self.current_json, exc)
            return None
        return data if isinstance(data, dict) else None

    def _write_current(self, meta: dict) -> None:
        fd, tmp_name = tempfile.mkstemp(prefix=".current-", suffix=".tmp", dir=str(self.out_dir))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(meta, fh, ensure_ascii=False, indent=2)
                fh.write("\n")
                fh.flush()
                os.fsync(fh.fileno())
            os.chmod(tmp_name, 0o644)
            os.replace(tmp_name, self.current_json)
            _fsync_dir(self.out_dir)
        except BaseException:
            Path(tmp_name).unlink(missing_ok=True)
            raise

    def _cleanup_versions(self, keep: set[str | None]) -> None:
        keep_names = {name for name in keep if name}
        for entry in self.out_dir.glob("wallpaper-*.png"):
            if entry.name in keep_names:
                continue
            try:
                entry.unlink()
            except OSError as exc:
                LOG.debug("could not remove old wallpaper %s: %s", entry, exc)
        now = time.time()
        for entry in self.out_dir.glob(".wallpaper-tmp-*.png"):
            try:
                if now - entry.stat().st_mtime > 3600:
                    entry.unlink()
            except OSError:
                pass


def _run_poll_loop(publisher: Publisher) -> int:
    stop = {"value": False}

    def on_terminate(*_args) -> None:
        stop["value"] = True

    signal.signal(signal.SIGTERM, on_terminate)
    signal.signal(signal.SIGINT, on_terminate)
    LOG.info("Gio unavailable; polling wallpaper settings every %ds", POLL_SECONDS)
    while not stop["value"]:
        try:
            publisher.poll(read_desktop_state())
        except Exception as exc:
            LOG.warning("poll failed: %s", exc)
        if stop["value"]:
            break
        time.sleep(POLL_SECONDS)
    return 0


def run_daemon(publisher: Publisher) -> int:
    gio = _load_gio()
    if gio is None:
        return _run_poll_loop(publisher)

    from gi.repository import GLib

    settings = (
        gio.Settings.new(BACKGROUND_SCHEMA),
        gio.Settings.new(INTERFACE_SCHEMA),
    )
    loop = GLib.MainLoop()
    pending = {"id": 0}

    def publish_now() -> None:
        try:
            publisher.poll(_state_from_gio(settings))
        except Exception as exc:
            LOG.warning("poll failed: %s", exc)

    def on_debounce() -> bool:
        pending["id"] = 0
        publish_now()
        return False

    def on_settings_changed(*_args) -> None:
        if pending["id"]:
            return
        pending["id"] = GLib.timeout_add(DEBOUNCE_MS, on_debounce)

    def on_poll_tick() -> bool:
        publish_now()
        return True

    def on_terminate(*_args) -> bool:
        loop.quit()
        return False

    settings[0].connect("changed::picture-uri", on_settings_changed)
    settings[0].connect("changed::picture-uri-dark", on_settings_changed)
    settings[1].connect("changed::color-scheme", on_settings_changed)
    GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, on_terminate)
    GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, on_terminate)

    publish_now()
    GLib.timeout_add_seconds(POLL_SECONDS, on_poll_tick)
    LOG.info("watching desktop wallpaper (Gio.Settings + %ds mtime/size poll)", POLL_SECONDS)
    loop.run()
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Publish the current desktop wallpaper to ~/RustDeskWallpapers/."
    )
    parser.add_argument("--once", action="store_true", help="publish once and exit")
    args = parser.parse_args(argv)
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
        stream=sys.stderr,
    )
    publisher = Publisher(Path(os.path.expanduser("~")) / OUT_DIR_NAME)
    if args.once:
        try:
            state = read_desktop_state()
        except Exception as exc:
            LOG.error("cannot read desktop settings: %s", exc)
            return 1
        try:
            publisher.poll(state)
        except Exception as exc:
            LOG.error("failed to publish wallpaper: %s; keeping the previous publish", exc)
            return 1
        return 0
    return run_daemon(publisher)


if __name__ == "__main__":
    sys.exit(main())
