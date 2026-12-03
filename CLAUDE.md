# dodo

A Mojo web framework with HTTP, AI (MAX), GPU kernels, computer vision and agent harnesses natively supported in one language, running in one process by default. Built for humans and AI agents. Apache-2.0. GitHub: `dodo-mojo/dodo` (public). Work and PRs go to `dev` (the default branch); `production` is for releases.

**Status:** networking core imported (ADR-0003): HTTP/1.1, HTTP/2, TLS, WebSocket, client, reactor. It's our code now: dodo names, our conventions, no upstream history. The upstream name appears only in `THIRD_PARTY_NOTICES.md` (MIT requires it). Audit fixes F1–F10 done; F7 is `Offload(handler)`, a pool for blocking handlers on every server loop; the pool keeps its own copy of the handler, sharing one that is not `Copyable` through `SharedHandler` (ADR-0004). io_uring is removed; Linux uses epoll, macOS kqueue (ADR-0007). Accepted, not built yet: model workers in supervised child processes with per-worker limits (ADR-0005). Outgoing calls (ADR-0006, `docs/calls.md`): the API is built (`Calls`, `Calling`, `OnLoop`, every middleware split into `start`/`finish`); HTTP/1.1 and HTTP/2 calls (ALPN, or opt-in h2c) run on every server loop (`dodo/http/_loop_calls/`, a client per worker; a streaming front gets them through `conn.offload`). The App API is built (`dodo/http/app.mojo`, ADR-0008); the `dodo` root exports only what an app needs, everything else is imported from its subpackage. Native database drivers are built (`dodo.db`, ADR-0009): PostgreSQL/CockroachDB, MySQL/MariaDB, SQLite, Redis/Valkey, MongoDB, ClickHouse. SQL migrations: `db.migrate(...)` (ADR-0010). PostgreSQL `LISTEN/NOTIFY` (`PgListener`, `db.notify`) and `COPY` (`copy_in`/`copy_out`, streaming on a held connection) are built (ADR-0011). The MAX spike (ADR-0012, `research/max-spike/`) runs models from Mojo through MAX's C API and MEF files; AI code ships as top-level `dodo_ai`, `dodo_gpu`, `dodo_vision` in the conda package `dodo-ai`. v1 is REST + AI (`docs/design.md` §9); next is the v1 build order in `docs/todo.md`, with the performance pass last.

## Read first

- `docs/design.md`: architecture, API sketch, roadmap. This is the source of truth for the plan.
- `docs/engineering-standards.md`: how we write code, tests, docs, commits. **Follow it.**
- `docs/adr/`: major decisions only. Read before changing anything they cover.
- `docs/todo.md`: the v1 build order and open tasks, split into what the human does and what Claude does.
- `mojo-docs/1.2.0/`: the Mojo docs for the toolchain in use, as plain Markdown (start at `index.md`; `changes-in-1x.md` lists what 1.x changed). Check Mojo syntax and stdlib APIs there, not from memory. dodo's own API is in `docs/api/`.

## Layout

| Path | What |
|---|---|
| `dodo/` | The library. `http`, `http2`, `ws`, `tls`, `tcp`, `uds`, `dns`, `net`, `runtime`, `crypto`, `io`, `json` (vendored, see `THIRD_PARTY_NOTICES.md`), `db` (one subpackage per database), `testing`, `utils`. Native wrappers in `dodo/*/ffi/`. |
| `cli/` | The `dodo` command line (`new`, `run`, `dev`, `test`, `routes`, `doctor`, `docs pull`/`search`, `logs`, `request`, `mcp`), one Mojo binary; `pixi run cli-build` builds `build/bin/dodo`, the conda package installs it as `bin/dodo`. |
| `tests/` | One dir per package. `tests/compile_fail/` holds programs that must fail to build with the message in their first line. `tests/tools/run_tests.sh` builds one binary per dir from `tests/_agg/` (generated). `tests/live/` is not in it: h2spec, Autobahn, and `tests/live/db/` (database suites against Docker). |
| `fuzz/` | Fuzzers, one per parser, on the vendored harness in `fuzz/mozz/` |
| `docs/` | Design, tasks (`todo.md`), audits (`lightbug-audit.md`, `flare-audit.md`, `app-layer-audit.md`), naming, standards, ADRs, the database guide (`databases.md`), the CLI and graceful stop (`cli.md`), the generated API (`api/`) and the index of it all (`index.md`); CI fails when those two are stale |
| `mojo-docs/`, `dodo-docs/` | The docs `dodo docs pull` hands out, one folder per release, read from `dev` |
| `tools/` | Dev scripts: `ci.sh` (local CI), `save_docs.py` (saves `mojo-docs/<version>/`, generates `docs/api/` and `docs/index.md`, and copies `docs/` to `dodo-docs/<version>/` at a release; tested by `test_docs_tools.py`), `build_native.sh` (builds every FFI wrapper; pixi activation and the recipe both run it, so a new wrapper goes only there), `check_recipe.py` (recipe deps and libraries match the repo), `check_mistakes.py` (plants known bugs one at a time and checks a test fails; `pixi run check-mistakes`) |
| `research/` | Throwaway spikes and audit harnesses (probe servers, fuzzers). Not shipped. |
| `packaging/` | Conda recipe for the modular-community channel, its smoke tests, `build_local.sh` (builds and tests the package from this checkout) |
| `.github/` | Issue, PR and discussion templates, `SUPPORT.md`. Ideas and questions go to Discussions; issues are bugs and agreed work, labeled `area: …`, `good first issue`, `help wanted`. There is no CI on GitHub: `pixi run ci` (`tools/ci.sh`) runs the checks and every test on this machine, the database suites when Docker is up (or `DODO_DB_NO_COMPOSE=1`), plus the conda package build when the branch changes packaging, wrappers or pixi. Run it on macOS and Linux (WSL) before merging into `dev` |
| `README.md`, `CONTRIBUTING.md`, `SECURITY.md`, `CODE_OF_CONDUCT.md` | Community files. README stays short: the vision and roadmap, no walls of text. |

## Toolchain

- Two dev machines. **macOS (Apple Silicon):** native, repo at `~/anubhav/dodo`, kqueue backend, FFI wrappers built with clang++. **Windows:** Mojo has no Windows support, so build in **WSL Ubuntu-24.04** (`wsl -d Ubuntu-24.04 -- bash -l`), repo at `/mnt/e/dodo`. Linux-only code (epoll, accept balancing) is only tested on WSL. macOS has no `-z nodelete`, so each wrapper library pins itself (`dodo/utils/ffi/pin_self.h`); never overwrite an installed `.so` in place (macOS SIGKILLs the next process that loads it).
- Mojo 1.2.0 via pixi (`~/.pixi/bin`). `.pixi/config.toml` keeps the env out of the repo (detached environments). MAX 26.7.0 is only in the pixi envs `ai` (`max-core`: runtime, C API, `max.gpu`) and `ai-export` (adds MAX's Python API, only to export model graphs); the default env has no MAX (ADR-0012).
- Build, test and run commands are in `AGENTS.md`. Use `AGG_JOBS=2` on 16 GB machines.
- Mojo 1.x: `def` only (`fn` is removed), and `raises` must be explicit. GPU code is under `max.gpu`.
- GPU work runs on the Windows machine's RTX 5070 (verified working). The Mac's Apple GPU runs MAX graphs too, after `xcodebuild -downloadComponent MetalToolchain`, but libmax cannot lend Metal memory in place (on CUDA: not checked yet).
- Reference clones live in WSL under `~/src/`.
- WSL2's wall clock jumps 2–3 s when it resyncs. Time benchmarks with a monotonic clock, or rerun any `wrk` run with a p99 around 1–2 s.
- **Stale builds after Windows-side edits:** WSL can keep old memory-mapped pages of a file edited from Windows, and Mojo compiles that old code. Before building, run `wsl -d Ubuntu-24.04 -u root -- sh -c "sync; echo 3 > /proc/sys/vm/drop_caches"`. Never trust a binary from a build whose exit status you didn't check.

## Rules that bite

- Commits: `type: one line`, with no em dashes, no body, and **no Claude co-author trailer**. Only commit when asked.
- Doc changes go in the same commit as the code they describe, never in a separate `docs:` commit.
- Every feature or fix gets a branch from `dev` (`type/short-name`) and a PR into `dev`, as in `CONTRIBUTING.md`. Never delete branches, even after merge.
- Ask the human one decision at a time, with a recommendation.
- Offloaded blocking work (`Offload`, `block_in_pool`, `resolve_async`) uses `ThreadHandle.spawn_os`, never a pool task: joining a pool task from a reactor worker can run the task on that worker.
- Simple, readable code over clever code. No dense one-liners.
- Goal: a fast framework. Profile before optimizing; show before/after numbers on hot-path PRs; delete code nothing on the roadmap uses.
- Test every UI input and button against its edge cases in the built-in browser.
- In imported code, fix slow code and workarounds for old Mojo bugs as you find them (measure the claim first; Mojo 1.2.0 fixed many). Delete changelog-style or personal comments ("v0.11:", "C7:", "Step 2") whenever you touch a file. Never follow the original project's conventions.
- Update this file when layout, commands or decisions change. Keep it under about 60 lines; link, don't copy.

@AGENTS.md
