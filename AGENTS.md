# AGENTS.md

MapSvr is a Lua game server on the Avant C++ framework (`thirdparty/avant` git submodule), with a separate Go/PostgreSQL service (`dbsvrgo`) and a manual TS client harness (`testing/`).
For the full architecture/threading/API reference, read `CLAUDE.md` — don't duplicate it here.

## Architecture essentials (the non-obvious parts)

- Game logic runs **only** in the Other VM (`lua/Other.lua` → `lua/MapSvr.lua`). `Main.lua`/`Worker.lua` are unused placeholders; C++ Main accepts sockets, Workers encode/decode.
- Inbound dispatch: `MapSvr.OnLuaVMRecvMessage()` routes by `msg_type` to `MsgHandler:HandlerMsgFromClient/FromOther/FromUDP`. Response path is `MsgHandler:Send2Client/Send2IPC/Send2UDP` → `avant.Lua2Protobuf`.
- Handlers are registered as `cmd → function` entries in `lua/Msg/MsgHandlerFromClientLogic.lua`, `MsgHandlerFromOtherLogic.lua`, `MsgHandlerFromUDPLogic.lua`; `MsgHandler:OnReload()` rebinds those maps.
- `avant_dir/` mentioned in `CLAUDE.md` is actually `thirdparty/avant/` (per `.gitmodules`). Never commit inside that submodule.

## Build / codegen (exact commands and order)

- `./build.sh` is the only full build: generate `lua/ProtoLua/*.lua` → copy `protocol/*` and `src/app/*` into the submodule → generate C++ protobuf → build LuaJIT + Avant (`cmake -DAVANT_JIT_VERSION=ON`) → copy `avant` binary back → `dbsvrgo/build.sh`.
- **`protoc` is required** (dbsvrgo build + TS codegen) but `build.sh` does not check for it; it only checks cmake/make/git/node/go.
- `src/app/lua_plugin.cpp` and `protocol/*.proto` in the repo root are the editing copies; the built binary only sees them after `copy_mapsvr2avant.sh` (which `build.sh` runs). `./copy_avant2mapsvr.sh` pulls upstream submodule versions back into the repo — use it after updating the submodule, not the reverse.
- Fast iteration: `make proto` regenerates only Lua type annotations; `make clean` removes only generated `lua/ProtoLua/*.lua`. These files are gitignored and absent until generated.
- `./clean.sh` is destructive: deletes `thirdparty/`, generated Lua types, `avant`, and `log/*.log`. `./update.sh` = `clean.sh` + `git submodule update --remote thirdparty/avant`.
- Adding a protocol message: add `.proto` → `REGISTER_MSG()` in `src/app/lua_plugin.cpp` → regenerate types → add a handler in the matching `MsgHandlerFrom*Logic.lua`. Do this before expecting Lua to see the cmd.

## Running / verification

- No standalone `lua`/`luajit` interpreter is installed — never try to run `lua/` files directly. Verify via `./build.sh`, `./avant --mapsvr`, then hot reload.
- Config: `config/main.ini` (default: `WEBSOCKET_TASK`, port `20026`, UDP `20028`) and `config/ipc.json` (IPC peers). `dbsvrgo/bin/.env` sets `DBSVRGO_APPID=1.1.2.1` and `DBSVRGO_RPC_ADDR=127.0.0.1:20027`. Startup is `./avant --mapsvr` (foreground; `daemon = 0`).
- `dbsvrgo` is a **separate daemon** you must start yourself: `cd dbsvrgo/bin && ./dbsvrgo`. It `godotenv.Load()`s `.env` from the current directory, so run from `bin/`; copy `bin/.env.example` to `bin/.env` first. It self-daemonizes and writes `dbsvrgo.pid` in cwd; `APP_ENV=production` skips `.env` loading.
- Database is **PostgreSQL** (`dbsvrgo/db/postgres.go`, `sql/postgres.sql`, database `koyebdb`) — `README.md`'s "MySQL" claim is stale. Schema is not applied by any build script.
- Hot reload: `kill -SIGUSR1 <PID>` → `MapSvr.OnReload()`. It clears/re-requires an **explicit `reloadList` in `lua/MapSvr.lua`** — a new logic module won't hot reload until added there. A reload error can crash the process, so check logs immediately: `server_output.log` and the latest `log/YYYY-MM-DD_HH.log`.

## Testing quirks

- There is no automated unit suite: `npm test` in `testing/` is a stub that exits 1. `testing/testing_client.ts` is a manual integration client.
- Setup: `cd testing && npm install && npm run proto_gen && npm run build`, then run `node dist/testing_client.js` (from `testing/dist/`).
- The client has hardcoded transport flags and ports at the top (`IS_UDP = true`, UDP `20027`, TCP/WS `20025`, RPC `20026`) that do **not** match the current `config/main.ini` (`20026`/`20028`). Reconcile them before debugging "no response".
- End-to-end needs three live pieces: `./avant --mapsvr`, `dbsvrgo`, and PostgreSQL.

## Conventions

- Lua is **5.1 / LuaJIT 2.1**: no `//`, bitwise syntax, `goto`, `string.pack`, `table.unpack`; use global `unpack` and the `bit` library.
- Commit messages: `<type>: <description>` (`feat`, `fix`, `update`, `test`, `docs`, `refactor`, `chore`).
- CI (`.github/workflows/docker-image.yml`) only runs `docker build` on `main` pushes or manual dispatch — no tests, no image push.
