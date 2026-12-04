"""Version checking, cached startup notifications, and self-update support for cue."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

from . import __version__
from .ai_client import _build_ssl_context
from .config import atomic_write_json, ensure_cue_dirs, read_json_safe

GITHUB_LATEST_RELEASE_API = "https://api.github.com/repos/abdullahmia/cue/releases/latest"
RAW_PACKAGE_JSON_URL = "https://raw.githubusercontent.com/abdullahmia/cue/main/package.json"
CUE_REPO_URL = "https://github.com/abdullahmia/cue.git"
CUE_INSTALL_SH_URL = "https://raw.githubusercontent.com/abdullahmia/cue/main/install.sh"
CUE_INSTALL_PS1_URL = "https://raw.githubusercontent.com/abdullahmia/cue/main/install.ps1"

UPDATE_CHECK_TTL_SECONDS = 43200  # 12 hours
PROMPT_COOLDOWN_SECONDS = 86400  # 24 hours


def parse_version(raw: str) -> tuple[int, ...]:
    """Parse a semantic version string like 'v0.3.1' into an integer tuple."""
    cleaned = str(raw or "").strip().lstrip("vV")
    core = cleaned.split("-", 1)[0].split("+", 1)[0]
    nums: list[int] = []
    for part in core.split("."):
        m = re.match(r"^(\d+)", part.strip())
        if not m:
            break
        nums.append(int(m.group(1)))
    while len(nums) < 3:
        nums.append(0)
    return tuple(nums[:4])


def is_newer_version(latest: str, current: str = __version__) -> bool:
    """Return True if latest represents a strictly newer version than current."""
    lat = str(latest or "").strip().lstrip("vV")
    cur = str(current or "").strip().lstrip("vV")
    if not lat or not any(ch.isdigit() for ch in lat):
        return False
    return parse_version(lat) > parse_version(cur)


def get_update_cache_path(home: Path | None = None) -> Path:
    return ensure_cue_dirs(home)["cache"] / "update_check.json"


def read_update_cache(home: Path | None = None) -> dict[str, Any]:
    raw = read_json_safe(get_update_cache_path(home), {})
    return raw if isinstance(raw, dict) else {}


def write_update_cache(data: dict[str, Any], home: Path | None = None) -> None:
    atomic_write_json(get_update_cache_path(home), data)


def fetch_latest_release(timeout: float = 2.5) -> dict[str, Any]:
    """Fetch latest cue version metadata from GitHub Releases (with raw package.json fallback)."""
    ctx = _build_ssl_context()
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": f"cue-cli/{__version__}",
    }
    req = urllib.request.Request(GITHUB_LATEST_RELEASE_API, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
            payload = json.loads(resp.read().decode("utf-8", errors="replace"))
        tag = str(payload.get("tag_name", "")).strip()
        ver = tag.lstrip("vV")
        if ver:
            return {
                "latest_version": ver,
                "tag_name": tag or f"v{ver}",
                "html_url": str(payload.get("html_url", f"https://github.com/abdullahmia/cue/releases/tag/{tag}")),
                "error": "",
            }
    except (urllib.error.URLError, urllib.error.HTTPError, json.JSONDecodeError, OSError, ValueError) as first_exc:
        fallback_req = urllib.request.Request(
            RAW_PACKAGE_JSON_URL,
            headers={"User-Agent": f"cue-cli/{__version__}"},
            method="GET",
        )
        try:
            with urllib.request.urlopen(fallback_req, timeout=timeout, context=ctx) as resp:
                pkg = json.loads(resp.read().decode("utf-8", errors="replace"))
            ver = str(pkg.get("version", "")).strip().lstrip("vV")
            if ver:
                return {
                    "latest_version": ver,
                    "tag_name": f"v{ver}",
                    "html_url": f"https://github.com/abdullahmia/cue/releases/tag/v{ver}",
                    "error": "",
                }
        except (urllib.error.URLError, urllib.error.HTTPError, json.JSONDecodeError, OSError, ValueError):
            return {"latest_version": "", "tag_name": "", "html_url": "", "error": str(first_exc)}
    return {"latest_version": "", "tag_name": "", "html_url": "", "error": "Unable to read latest version."}


def get_cached_update_status(
    home: Path | None = None,
    ttl_seconds: int = UPDATE_CHECK_TTL_SECONDS,
    cooldown_seconds: int = PROMPT_COOLDOWN_SECONDS,
) -> dict[str, Any]:
    """Read local update cache synchronously without making network requests."""
    now = int(time.time())
    cache = read_update_cache(home)
    last_checked = int(cache.get("last_checked_at", 0) or 0)
    latest = str(cache.get("latest_version", "") or "").strip().lstrip("vV")
    tag_name = str(cache.get("tag_name", "") or (f"v{latest}" if latest else ""))
    html_url = str(cache.get("html_url", "") or (f"https://github.com/abdullahmia/cue/releases/tag/{tag_name}" if tag_name else ""))
    update_available = is_newer_version(latest, __version__)
    stale = (now - last_checked) >= ttl_seconds or not latest
    prompted_ver = str(cache.get("last_prompted_version", "") or "").strip().lstrip("vV")
    prompted_at = int(cache.get("last_prompted_at", 0) or 0)
    should_prompt = bool(
        update_available
        and (prompted_ver != latest or (now - prompted_at) >= cooldown_seconds)
    )
    return {
        "current_version": __version__,
        "latest_version": latest or __version__,
        "tag_name": tag_name or f"v{__version__}",
        "html_url": html_url,
        "update_available": update_available,
        "stale": stale,
        "should_prompt": should_prompt,
        "last_checked_at": last_checked,
        "error": str(cache.get("error", "") or ""),
    }


def mark_update_prompted(version: str, home: Path | None = None) -> None:
    """Record that the user was prompted about a specific version to avoid repetitive prompts."""
    cache = read_update_cache(home)
    cache["last_prompted_version"] = str(version or "").strip().lstrip("vV")
    cache["last_prompted_at"] = int(time.time())
    write_update_cache(cache, home)


def check_for_update(
    home: Path | None = None,
    force: bool = False,
    timeout: float = 2.5,
) -> dict[str, Any]:
    """Check whether a newer version of cue is released, using cache unless forced or stale."""
    now = int(time.time())
    cache = read_update_cache(home)
    last_checked = int(cache.get("last_checked_at", 0) or 0)
    cached_latest = str(cache.get("latest_version", "") or "").strip().lstrip("vV")

    if not force and cached_latest and (now - last_checked) < UPDATE_CHECK_TTL_SECONDS:
        st = get_cached_update_status(home)
        st["from_cache"] = True
        return st

    fetched = fetch_latest_release(timeout=timeout)
    latest = str(fetched.get("latest_version", "") or "").strip().lstrip("vV")
    err = str(fetched.get("error", "") or "")
    new_cache = dict(cache)
    new_cache["last_checked_at"] = now
    new_cache["error"] = err
    if latest:
        new_cache["latest_version"] = latest
        new_cache["tag_name"] = fetched.get("tag_name") or f"v{latest}"
        new_cache["html_url"] = fetched.get("html_url") or f"https://github.com/abdullahmia/cue/releases/tag/v{latest}"
    write_update_cache(new_cache, home)

    st = get_cached_update_status(home)
    st["from_cache"] = False
    if err and not latest:
        st["error"] = err
    return st


def detect_install_method(plugin_dir: Path | None = None) -> tuple[str, Path]:
    """Detect whether cue runs from Homebrew Cellar/opt, a git clone, or standalone installer."""
    raw_root = Path(plugin_dir) if plugin_dir else Path(__file__).resolve().parent.parent
    resolved = raw_root.resolve()
    parts_low = {p.lower() for p in resolved.parts}
    raw_parts_low = {p.lower() for p in raw_root.parts}
    if (resolved / ".git").exists():
        return "git", resolved
    if (
        ("cellar" in parts_low and "cue-zsh" in parts_low)
        or ("opt" in raw_parts_low and "cue-zsh" in raw_parts_low)
    ):
        return "homebrew", resolved
    return "installer", resolved


def read_installed_version(plugin_dir: Path) -> str:
    """Read __version__ directly from disk after an update completes."""
    init_file = plugin_dir / "engine" / "__init__.py"
    if init_file.is_file():
        try:
            text = init_file.read_text(encoding="utf-8", errors="replace")
            m = re.search(r'__version__\s*=\s*"([^"]+)"', text)
            if m:
                return m.group(1).strip()
        except OSError:
            pass
    return __version__


def _stop_running_daemon(home: Path | None = None) -> None:
    meta_path = ensure_cue_dirs(home)["cache"] / "daemon.json"
    meta = read_json_safe(meta_path, {})
    if isinstance(meta, dict):
        pid = int(meta.get("pid", 0) or 0)
        if pid:
            try:
                os.kill(pid, 15)
            except OSError:
                pass
    try:
        meta_path.unlink(missing_ok=True)
    except OSError:
        pass


def perform_update(
    plugin_dir: Path | None = None,
    home: Path | None = None,
    yes: bool = False,
) -> dict[str, Any]:
    """Self-update cue via Homebrew, git pull, or official installer script."""
    old_ver = __version__
    method, root = detect_install_method(plugin_dir)

    if method == "homebrew":
        if not shutil.which("brew"):
            return {
                "ok": False,
                "method": "homebrew",
                "old_version": old_ver,
                "new_version": old_ver,
                "updated": False,
                "message": "Homebrew (`brew`) not found in PATH.",
            }
        env = dict(os.environ, HOMEBREW_NO_ENV_HINTS="1")
        _stop_running_daemon(home)
        up_cmd = ["brew", "update"]
        r1 = subprocess.run(up_cmd, env=env, text=True, check=False)
        if r1.returncode != 0:
            return {
                "ok": False,
                "method": "homebrew",
                "old_version": old_ver,
                "new_version": old_ver,
                "updated": False,
                "message": "`brew update` failed.",
            }
        upg_kwargs: dict[str, Any] = {"env": env, "text": True, "check": False}
        if yes or not sys.stdin.isatty():
            upg_kwargs["input"] = "y\n"
        r2 = subprocess.run(["brew", "upgrade", "cue-zsh"], **upg_kwargs)
        if r2.returncode != 0:
            return {
                "ok": False,
                "method": "homebrew",
                "old_version": old_ver,
                "new_version": old_ver,
                "updated": False,
                "message": "`brew upgrade cue-zsh` failed.",
            }
        opt_share = root
        try:
            pref = subprocess.run(["brew", "--prefix", "cue-zsh"], capture_output=True, text=True, check=False)
            if pref.returncode == 0 and pref.stdout.strip():
                cand = Path(pref.stdout.strip()) / "share" / "cue-zsh"
                if cand.exists():
                    opt_share = cand
        except OSError:
            pass
        new_ver = read_installed_version(opt_share)
        cache = read_update_cache(home)
        cache["last_checked_at"] = int(time.time())
        cache["latest_version"] = new_ver
        cache["last_prompted_version"] = new_ver
        cache["error"] = ""
        write_update_cache(cache, home)
        return {
            "ok": True,
            "method": "homebrew",
            "old_version": old_ver,
            "new_version": new_ver,
            "updated": parse_version(new_ver) > parse_version(old_ver),
            "message": f"Updated Homebrew cue-zsh to v{new_ver}.",
        }

    if method == "git":
        if not shutil.which("git"):
            return {
                "ok": False,
                "method": "git",
                "old_version": old_ver,
                "new_version": old_ver,
                "updated": False,
                "message": "`git` is required to update the local clone.",
            }
        st_proc = subprocess.run(
            ["git", "-C", str(root), "status", "--porcelain"],
            capture_output=True,
            text=True,
            check=False,
        )
        if st_proc.stdout.strip():
            return {
                "ok": False,
                "method": "git",
                "dirty": True,
                "old_version": old_ver,
                "new_version": old_ver,
                "updated": False,
                "message": f"Local uncommitted changes in {root}; commit or stash changes first, or run `git pull --rebase`.",
            }
        _stop_running_daemon(home)
        # Ensure origin points to canonical lowercase URL if it pointed to old casing
        rem = subprocess.run(["git", "-C", str(root), "remote", "get-url", "origin"], capture_output=True, text=True, check=False)
        if rem.returncode == 0 and "abdullahmia/Cue" in rem.stdout:
            subprocess.run(["git", "-C", str(root), "remote", "set-url", "origin", CUE_REPO_URL], check=False)

        pull_proc = subprocess.run(["git", "-C", str(root), "pull", "--ff-only", "--tags", "origin", "main"], capture_output=True, text=True, check=False)
        if pull_proc.returncode != 0:
            f_proc = subprocess.run(["git", "-C", str(root), "fetch", "--depth", "1", "--tags", "origin", "main"], capture_output=True, text=True, check=False)
            if f_proc.returncode != 0:
                return {
                    "ok": False,
                    "method": "git",
                    "old_version": old_ver,
                    "new_version": old_ver,
                    "updated": False,
                    "message": (f_proc.stderr or pull_proc.stderr or "git fetch failed").strip(),
                }
            subprocess.run(["git", "-C", str(root), "checkout", "-q", "-B", "main", "origin/main"], check=False)
            subprocess.run(["git", "-C", str(root), "reset", "--hard", "origin/main"], check=False)

        bin_cue = root / "bin" / "cue"
        if bin_cue.exists():
            try:
                os.chmod(bin_cue, 0o755)
            except OSError:
                pass
        local_bin = Path.home() / ".local" / "bin" / "cue"
        if local_bin.parent.is_dir() and os.access(local_bin.parent, os.W_OK):
            try:
                if local_bin.is_symlink() or not local_bin.exists():
                    if local_bin.is_symlink():
                        local_bin.unlink()
                    os.symlink(bin_cue, local_bin)
            except OSError:
                pass

        new_ver = read_installed_version(root)
        cache = read_update_cache(home)
        cache["last_checked_at"] = int(time.time())
        cache["latest_version"] = new_ver
        cache["last_prompted_version"] = new_ver
        cache["error"] = ""
        write_update_cache(cache, home)
        return {
            "ok": True,
            "method": "git",
            "old_version": old_ver,
            "new_version": new_ver,
            "updated": parse_version(new_ver) > parse_version(old_ver),
            "message": f"Updated cue in {root} to v{new_ver}.",
        }

    # Fallback standalone installer execution
    _stop_running_daemon(home)
    if os.name == "nt":
        ps_bin = shutil.which("pwsh") or shutil.which("powershell")
        if not ps_bin:
            return {"ok": False, "method": "installer", "old_version": old_ver, "new_version": old_ver, "updated": False, "message": "PowerShell not found."}
        proc = subprocess.run([ps_bin, "-NoProfile", "-Command", f"irm {CUE_INSTALL_PS1_URL} | iex"], check=False)
    else:
        inst = root / "install.sh"
        if not inst.exists():
            proc = subprocess.run(["bash", "-c", f"curl -fsSL {CUE_INSTALL_SH_URL} | bash"], check=False)
        else:
            proc = subprocess.run(["bash", str(inst)], check=False)

    if proc.returncode != 0:
        return {
            "ok": False,
            "method": "installer",
            "old_version": old_ver,
            "new_version": old_ver,
            "updated": False,
            "message": "Installer update failed.",
        }
    new_ver = read_installed_version(root)
    cache = read_update_cache(home)
    cache["last_checked_at"] = int(time.time())
    cache["latest_version"] = new_ver
    cache["last_prompted_version"] = new_ver
    cache["error"] = ""
    write_update_cache(cache, home)
    return {
        "ok": True,
        "method": "installer",
        "old_version": old_ver,
        "new_version": new_ver,
        "updated": parse_version(new_ver) > parse_version(old_ver),
        "message": f"Updated cue to v{new_ver}.",
    }
