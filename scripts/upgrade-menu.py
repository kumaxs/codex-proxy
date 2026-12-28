#!/usr/bin/env python3
"""Upgrade a trusted, locally built app without unloading an active relay."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import tempfile
from datetime import datetime

USER = Path.home()
APPS = USER / "Applications"
SUPPORT = USER / "Library/Application Support"
RUNTIME = SUPPORT / "Codex Proxy"
APP = APPS / "Codex Proxy.app"
OLD = APPS / "Antigravity Proxy.app"
IDENTIFIER = "io.github.kumaxs.codex-proxy"


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def owned(path):
    info = path.lstat()
    require(not path.is_symlink() and info.st_uid == os.getuid() and not info.st_mode & 0o022,
            "unexpected ownership, link or permissions: " + str(path))


def identity(bundle):
    owned(bundle)
    plist = bundle / "Contents/Info.plist"
    require(plist.resolve() == plist, "unexpected linked bundle metadata")
    return plistlib.loads(plist.read_bytes())["CFBundleIdentifier"]


def verify(bundle):
    require(identity(bundle) == IDENTIFIER and (bundle / "Contents/MacOS/CodexProxy").is_file(),
            "not a native Codex Proxy build")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(bundle)], check=True)


def snapshot(resources):
    data = subprocess.check_output(["/usr/bin/python3", "-I", "-B", str(resources / "status.py")], timeout=20)
    return json.loads(data)


def replace(src, target, mode):
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as out:
        tmp = Path(out.name)
        try:
            out.write(src.read_bytes())
            out.flush()
            os.fchmod(out.fileno(), mode)
            os.replace(tmp, target)
        finally:
            tmp.unlink(missing_ok=True)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--apply", action="store_true", help="default: dry run")
    parser.add_argument("--archive-wrapper", action="store_true", help="move the verified legacy shortcut into the backup")
    args = parser.parse_args()
    src = args.bundle.absolute()
    require(src.resolve() != APP.resolve(), "select a separate, trusted build")
    verify(src)
    for path in (APPS, RUNTIME, RUNTIME / "config", RUNTIME / "bin", RUNTIME / "lib",
                 RUNTIME / ".codex-proxy-manifest", RUNTIME / "config/codex-proxy.conf"):
        owned(path)
    require(identity(APP) == IDENTIFIER, "existing app does not belong to this project")
    processes = subprocess.check_output(["/bin/ps", "-axo", "comm="], text=True).splitlines()
    for bundle in (APP, OLD):
        require(not any(p.strip().startswith(str(bundle) + "/") for p in processes),
                "quit the proxy UI before upgrading")
    archive = args.archive_wrapper and OLD.exists()
    if archive:
        require(identity(OLD) == "com.kumaxs.antigravity-proxy", "unexpected shortcut")
    res = src / "Contents/Resources"
    info = snapshot(res)
    require(src.is_relative_to(USER) and all(not part.is_symlink() for part in src.rglob("*")),
            "select a local bundle without links")
    require(not any(p.is_symlink() for p in (APP.parent, SUPPORT, RUNTIME)), "unexpected linked runtime")
    files = []
    for group in ("bin", "lib"):
        for f in sorted((res / group).iterdir()):
            require(f.is_file() and not f.is_symlink() and f.suffix in (".sh", ".py"), "unexpected support file")
            files.append((f, RUNTIME / group / f.name))
    if info["role"] in ("client", "gateway"):
        profile = RUNTIME / "config/route.json"
        owned(profile)
        cfg = json.loads(profile.read_text())
        folder = SUPPORT / cfg["folder"]
        owned(folder)
        require(folder.parent == SUPPORT and folder.resolve() == folder, "invalid link directory")
        plist = USER / "Library/LaunchAgents" / (cfg["label"] + ".plist")
        require(plist.parent == USER / "Library/LaunchAgents", "unexpected job path")
        owned(plist)
        job = plistlib.loads(plist.read_bytes())
        require(job["Label"] == cfg["label"] and job["ProgramArguments"][-2:] ==
                [str(folder / "link.py"), cfg.get("jobRole", cfg["role"])], "unexpected link job")
        files.append((res / "link.py", folder / "link.py"))
    changed = []
    for origin, target in files:
        owned(target)
        require(target.is_file(), "expected existing regular file")
        if target.read_bytes() != origin.read_bytes():
            changed.append((origin, target))
    print("Role", info["role"], "updated components", [p.name for _, p in changed], "archive wrapper", archive)
    if not args.apply:
        print("Dry run complete")
        return
    backups = SUPPORT / "Codex Proxy Backups"
    backups.mkdir(mode=0o700, exist_ok=True)
    owned(backups)
    backup = Path(tempfile.mkdtemp(prefix=datetime.now().strftime("%Y%m%d-%H%M%S-"), dir=backups))
    print("Backup", backup)
    previous, wrapper = backup / "menu.previous", backup / "shortcut.previous"
    staged = backup / "staged.app"
    shutil.copytree(src, staged)
    verify(staged)
    saved = []
    try:
        for origin, target in changed:
            saved_file = backup / target.name
            shutil.copy2(target, saved_file)
            saved.append((saved_file, target))
            replace(origin, target, stat.S_IMODE(target.stat().st_mode))
        APP.rename(previous)
        staged.rename(APP)
        if archive:
            OLD.rename(wrapper)
        verify(APP)
        after = snapshot(APP / "Contents/Resources")
        require(all(after[k] == info[k] for k in ("role", "port", "relay")), "unexpected route change")
        require(all(not info[k] or after[k] for k in ("upstream", "relayOK", "linked")), "listener changed")
        require(all(a.read_bytes() == b.read_bytes() for a, b in files), "support files differ")
    except BaseException:
        if wrapper.exists():
            wrapper.rename(OLD)
        if previous.exists():
            if APP.exists():
                APP.rename(backup / "failed-build")
            previous.rename(APP)
        for original, target in reversed(saved):
            replace(original, target, stat.S_IMODE(original.stat().st_mode))
        raise
    print("Verified app and active listeners. No services restarted.")


if __name__ == "__main__":
    main()
