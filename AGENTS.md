# AGENTS.md

MapSvr: a game server framework built on top of [Avant](https://github.com/mfavant/avant) (a C++
framework vendored as the git submodule `thirdparty/avant`). Game logic is written in Lua; database
access is a separate Go service (`dbsvrgo`). All inter-process communication is asynchronous
Protobuf messages over TCP / UDP / WebSocket.

## Architecture (read this first)

- `thirdparty/avant` is a **git submodule** (the C++ core). Do not edit it directly; the copy
  scripts below sync files into it.
- `src/app/lua_plugin.cpp` / `.h` — the C++↔Lua bridge. Protocol `Cmd` → message registration
  happens here via `REGISTER_MSG(...)`.
- `protocol/*.proto` — the single source of truth for all messages.
- `lua/` — all game logic (101 files). `lua/Init.lua` sets `package.path` for each subdirectory and
  is the entry point; it requires `Main.lua`, which drives `MapSvr.lua`.
- `dbsvrgo/` — Go database service (PostgreSQL via `lib/pq`). All DB operations live here.
- `config/main.ini` + `config/ipc.json` — server config (app_id, ip, port, worker_cnt,
  max_client_cnt, task_type, lua_dir, SSL certs) and IPC endpoints.
- AppIds: Avant = `1.1.1.1`, dbsvrgo = `1.1.2.1`.

## Build & run

```bash
./build.sh        # master build, 6 steps, ORDER MATTERS
```

The 6 steps, in order: (1) generate Lua proto types via `node ./codegen/generate_proto_lua.js`,
(2) copy MapSvr files into Avant, (3) generate C++ proto code, (4) compile the Avant C++ core
(LuaJIT + cmake), (5) copy the built binary back, (6) build `dbsvrgo` (Go).

```bash
./avant --mapsvr   # run the server (this is the Docker CMD)
./clean.sh        # remove thirdparty, generated Lua proto, built binaries, logs
./update.sh       # clean.sh, then update the avant submodule
```

Copy scripts (don't hand-edit `thirdparty/avant`): `copy_mapsvr2avant.sh` (proto + src/app → avant),
`copy_avant_bin.sh` (binary → mapsvr), `copy_avant2mapsvr.sh` (avant → mapsvr).

## Code generation (two generators, both output is gitignored)

- **Proto → Lua type annotations:** `make proto` runs
  `node ./codegen/generate_proto_lua.js ./protocol/ ./lua/ProtoLua/`. Generated files match
  `lua/ProtoLua/*.lua` and are gitignored. `make clean` deletes them.
- **Proto → Go:** `dbsvrgo/build.sh` requires `protoc`, installs `protoc-gen-go`, generates into
  `dbsvrgo/proto_res/` (gitignored), then builds `bin/dbsvrgo`.

## Lua conventions

- Module naming: `<Domain><Role>.lua`, where Role ∈ {`Data`, `Logic`, `MgrData`, `MgrLogic`,
  `LogicType`, `MgrLogicType`, `FromClientLogic`, `FromOtherLogic`, `FromUDPLogic`}.
- Message handling is centralized in `lua/Msg/MsgHandlerLogic.lua`, exposing
  `HandlerMsgFromUDP` / `HandlerMsgFromOther` / `HandlerMsgFromClient` and
  `Send2UDP` / `Send2IPC` / `Send2Client`.
- Circular `require` dependencies are a known trap — see `FAQ.md`.

## dbsvrgo (Go)

- Go 1.24. Reads a `.env` file (template: `dbsvrgo/bin/.env.example`); `.env` is skipped when
  `APP_ENV=production`.
- Env vars: `DBSVRGO_RPC_ADDR`, `DBSVRGO_APPID`, and
  `DBSVRGO_DB_{HOST,PORT,USER,PASSWORD,DBNAME,SSLMODE}`.

## Operational gotchas

- **Hot-reload:** `kill -SIGUSR1 <PID>` triggers `MapSvr.OnReload`. An error during reload crashes
  the process and may interrupt in-flight DB persistence (data loss / rollback). Use with caution.
- **Safe shutdown:** send the UDP shutdown protocol (`ProtoUDPSafeStopReq` / `ProtoUDPSafeStopRes`)
  to invoke `MapSvr.OnSafeStop()` (kicks players, persists data, rejects new logins).

## Testing

`testing/` is a TypeScript UDP/TCP/WebSocket protocol debug client:
`npm install` → `npm run proto_gen` (ts-proto) → `npm run build` (tsc), then run
`node testing_client.js` from `dist/`.

The 3D game client for debugging is the Godot client `mapclient` (a separate
project, not in this repo). Do not reintroduce a browser/HTML 3D client;
server physics constants and collision radii must match `mapclient`'s local
prediction.

## Lua static checks (EmmyLua)

Verify Lua errors/warnings headlessly with `tools/emmy_diag.py` (Python 3, stdlib only):

```bash
make proto                 # only if lua/ProtoLua/*.lua are missing (generated, gitignored)
python3 tools/emmy_diag.py          # all diagnostics, grouped by file
python3 tools/emmy_diag.py --no-hints  # Error/Warning only
```

- It locates the `emmylua_ls` binary bundled with the VSCode EmmyLua extension
  (`~/.vscode/extensions/tangzx.emmylua-*/server/emmylua_ls`, highest version wins;
  override with the `EMMYLUA_LS` env var) and drives it over stdio LSP with the
  repo root as workspace, collecting `textDocument/publishDiagnostics` for every
  `lua/**/*.lua` file. Exit code: **1 if any Error (severity 1) or Warning (2),
  0 if only Hints (4) or clean**.
- VSCode's Problems panel is the interactive view but is **not persisted to disk**:
  `~/.local/share/emmylua_ls/logs/<workspace>.log` only records INFO-level
  startup/config (`diagnostics.enable: true`, `diagnosticInterval: 500` from
  `.emmyrc.json`, which only sets `workspace.ignoreDir`). Do not rely on that log
  for diagnostics; re-run the script (or open VSCode) instead.
- Hints are mostly `unused` (unused parameters/`self`, fix by prefixing `_` or
  changing `:` to `.`) and do not block; `Error`/`Warning` (e.g. `syntax-error`,
  `undefined-field`, `missing-fields`) do. A single syntax error can cascade into
  spurious `missing-fields`/`undefined-field` warnings in the same table — fix the
  syntax first and re-run.
- Do not kill the `emmylua_ls` process owned by a running VSCode window; the
  script spawns its own instance.

## Pointers

- `README.md` — build, protocol registration, EmmyLua debugging setup.
- `FAQ.md` — Lua circular-dependency issue.
- `Dockerfile` — full build on `ubuntu:latest`; CI (`.github/workflows/docker-image.yml`) pushes
  `gaowanlu/mapsvrgo`.