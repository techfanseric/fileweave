#!/bin/bash
# 构建并安装 FileWeave Mac 到 /Applications，然后启动。
# 这才是「正式安装」入口 —— 本机日常运行的就是这个路径下的 app。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="FileWeave Mac"
DEST="/Applications/$APP_NAME.app"

echo "==> 构建"
"$ROOT/build.sh"

echo "==> 安装到 $DEST"
STAGING="$(mktemp -d "/Applications/.fileweave-install.XXXXXX")"
trap 'if [ ! -d "$STAGING/Previous.app" ]; then rm -rf "$STAGING"; fi' EXIT
ditto "$ROOT/build/$APP_NAME.app" "$STAGING/$APP_NAME.app"
codesign --verify --deep --strict "$STAGING/$APP_NAME.app"

# Stop only the installed host and its known listeners. QA and development copies stay running.
/usr/bin/python3 - "$DEST" "$ROOT" "$HOME/Library/Application Support/FileWeave/Bridge" <<'PYCODE'
from pathlib import Path
import os, re, signal, subprocess, sys, time

destination, root, state = map(Path, sys.argv[1:])
exe = str(destination / "Contents" / "MacOS" / "FileWeaveMac")
runtime = destination / "Contents" / "Resources" / "BridgeRuntime"
bridge_owners = [
    (str(root / "bridge.py"), str(root / ".state")),
    (str(runtime / "bridge.py"), str(state)),
]

def processes():
    result = []
    for line in subprocess.check_output(["ps", "-axo", "pid=,ppid=,command="], text=True).splitlines():
        match = re.match(r"\s*(\d+)\s+(\d+)\s+(.*)", line)
        if match:
            result.append((int(match[1]), int(match[2]), match[3]))
    return result

def installed_bridge(command):
    return any(script + " --state " + bridge_state + " --" in command
               or command.endswith(script + " --state " + bridge_state)
               for script, bridge_state in bridge_owners)

def terminate(pid):
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        pass

rows = processes()
apps = {pid for pid, _, command in rows if command == exe or command.startswith(exe + " ")}
helpers = {pid for pid, parent, command in rows
           if parent in apps and (installed_bridge(command) or str(runtime / "finder_dav.py") in command)}
for pid in apps:
    terminate(pid)
for pid, _, command in processes():
    if pid in helpers and (installed_bridge(command) or str(runtime / "finder_dav.py") in command):
        terminate(pid)
deadline = time.monotonic() + 5
pending = apps | helpers
while time.monotonic() < deadline and any(pid in pending for pid, _, _ in processes()):
    time.sleep(0.1)
if any(pid in pending for pid, _, _ in processes()):
    raise SystemExit("The previous app or its server has not exited; installation stopped.")
PYCODE

BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/fileweave-app-backup.XXXXXX")"
if [ -d "$DEST" ]; then
    ditto "$DEST" "$BACKUP/$APP_NAME.app"
    mv "$DEST" "$STAGING/Previous.app"
fi
if ! mv "$STAGING/$APP_NAME.app" "$DEST"; then
    if [ -d "$STAGING/Previous.app" ]; then mv "$STAGING/Previous.app" "$DEST"; fi
    exit 1
fi
rm -rf "$STAGING/Previous.app"
echo "Previous app backup: $BACKUP"
# build.sh 已签好。**这里不能再用 ad-hoc 重签**：
# 签名与路径无关，拷贝不破坏它；重签一次身份就变了。
codesign --verify --deep --strict "$DEST" 2>&1 | tail -2

echo "==> Install CLI / 安装 CLI"
"$ROOT/install-cli.sh" "$DEST"

echo "==> 启动"
open -a "$DEST"

echo
echo "完成。菜单栏图标会在配对手机连接后显示。"
echo "注意：手机侧需要与这台 Mac 完成配对，录音功能需要手机打开共享文件夹。"
