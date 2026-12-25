#!/usr/bin/env python3
"""Headless EmmyLua diagnostics check for this repo.

VSCode's Problems panel is the interactive view, but it is not persisted to
disk (the server log under ~/.local/share/emmylua_ls/logs/ only contains
INFO-level startup/config records). This script instead drives the bundled
`emmylua_ls` binary over stdio LSP the same way VSCode does, collects the
`textDocument/publishDiagnostics` notifications for every `lua/**/*.lua`
file, and prints them grouped by file.

Exit code: 1 if any Error (severity 1) or Warning (severity 2) is reported,
0 if only Hints (severity 4) / clean. Hints (e.g. `unused`) are reported but
do not fail the check.

Usage:
    python3 tools/emmy_diag.py [--root DIR] [--timeout SEC] [--no-hints]
    EMMYLUA_LS=/path/to/emmylua_ls python3 tools/emmy_diag.py
"""
import argparse
import collections
import glob
import json
import os
import sys
import threading
import time

SEVERITY = {1: "Error", 2: "Warning", 3: "Information", 4: "Hint"}


def find_server(explicit=None):
    if explicit:
        return explicit
    env = os.environ.get("EMMYLUA_LS")
    if env:
        return env
    pattern = os.path.expanduser("~/.vscode/extensions/tangzx.emmylua-*/server/emmylua_ls")
    candidates = sorted(glob.glob(pattern))
    if not candidates:
        sys.exit("emmylua_ls not found. Install the VSCode EmmyLua extension "
                 "(tangzx.emmylua) or set EMMYLUA_LS to the binary path.")
    return candidates[-1]  # highest version sorts last


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                    help="repo root (default: parent of this script's directory)")
    ap.add_argument("--timeout", type=float, default=30.0,
                    help="max seconds to wait for publishDiagnostics for all files")
    ap.add_argument("--no-hints", action="store_true", help="hide Hint-level diagnostics")
    args = ap.parse_args()
    root = os.path.abspath(args.root)
    root_uri = "file://" + root
    lua_files = sorted(glob.glob(os.path.join(root, "lua", "**", "*.lua"), recursive=True))
    if not lua_files:
        sys.exit(f"no Lua files found under {root}/lua")

    import subprocess
    proc = subprocess.Popen([find_server(), "--communication", "stdio", "--log-path", "none"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL)

    def send(obj):
        data = json.dumps(obj).encode()
        proc.stdin.write(b"Content-Length: %d\r\n\r\n" % len(data) + data)
        proc.stdin.flush()

    def read_msg():
        headers = {}
        while True:
            line = proc.stdout.readline()
            if not line:
                return None
            line = line.decode().strip()
            if not line:
                break
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip()] = v.strip()
        n = int(headers.get("Content-Length", 0))
        if not n:
            return None
        body = proc.stdout.read(n)
        return json.loads(body) if body else None

    # initialize, synchronously waiting for the response (id=1). Sending
    # `initialized` / diagnostics requests before this returns can kill the server.
    send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "processId": None, "rootUri": root_uri, "rootPath": root,
        "capabilities": {"textDocument": {"publishDiagnostics": {"relatedInformation": True}},
                         "workspace": {"workspaceFolders": True}},
        "workspaceFolders": [{"uri": root_uri, "name": os.path.basename(root)}],
        "clientInfo": {"name": "emmy_diag", "version": "1.0"}}})
    for _ in range(200):
        m = read_msg()
        if m is None:
            sys.exit(f"server exited during initialize (poll={proc.poll()})")
        if m.get("id") == 1:
            break
    else:
        sys.exit("no initialize response from emmylua_ls")

    send({"jsonrpc": "2.0", "method": "initialized", "params": {}})

    results, lock = {}, threading.Lock()
    stop = threading.Event()

    def reader():
        while not stop.is_set():
            try:
                m = read_msg()
            except Exception:
                return
            if m is None:
                return
            if m.get("method") == "textDocument/publishDiagnostics":
                with lock:
                    results[m["params"]["uri"]] = m["params"].get("diagnostics", [])
            elif m.get("id") is not None and "method" in m:
                # server -> client request: answer with null result
                send({"jsonrpc": "2.0", "id": m["id"], "result": None})

    threading.Thread(target=reader, daemon=True).start()

    deadline = time.time() + args.timeout
    while time.time() < deadline:
        with lock:
            if len(results) >= len(lua_files):
                break
        time.sleep(0.5)
    with lock:
        snapshot = dict(results)

    try:
        send({"jsonrpc": "2.0", "id": 9999, "method": "shutdown", "params": None})
        time.sleep(0.5)
        send({"jsonrpc": "2.0", "method": "exit"})
    except BrokenPipeError:
        pass
    try:
        proc.wait(timeout=5)
    except Exception:
        proc.kill()
    stop.set()

    shown = 0
    counts = collections.Counter()
    for uri in sorted(snapshot):
        diags = [d for d in snapshot[uri]
                 if not (args.no_hints and d.get("severity") == 4)]
        if not diags:
            continue
        print(f"\n## {uri.replace(root_uri + '/', '')} ({len(diags)})")
        for d in sorted(diags, key=lambda d: (d["range"]["start"]["line"],
                                              d["range"]["start"]["character"])):
            r = d["range"]["start"]
            print(f"  L{r['line'] + 1}:{r['character'] + 1} "
                  f"[{SEVERITY.get(d.get('severity'), d.get('severity'))}] "
                  f"{d.get('code', '')} — {d.get('message', '')}")
        shown += len(diags)
        for d in diags:
            counts[str(d.get("code"))] += 1

    by_sev = collections.Counter(
        SEVERITY.get(d.get("severity"), d.get("severity"))
        for diags in snapshot.values() for d in diags)
    missing = len(lua_files) - len(snapshot)
    print(f"\n=== files reported: {len(snapshot)}/{len(lua_files)}"
          + (f" (missing: {missing})" if missing else "")
          + f", files with diagnostics: {sum(1 for v in snapshot.values() if v)}, "
          + f"total: {sum(len(v) for v in snapshot.values())} ===")
    for sev in ("Error", "Warning", "Information", "Hint"):
        if by_sev.get(sev):
            print(f"  {sev}: {by_sev[sev]}")
    if counts:
        print("=== By code ===")
        for k, v in counts.most_common():
            print(f"  {k}: {v}")
    return 1 if (by_sev.get("Error") or by_sev.get("Warning")) else 0


if __name__ == "__main__":
    sys.exit(main())
