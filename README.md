# Totenschloss

Repository hosted on Twig: <https://twig.silenlocatelli.ch/stranded/totenschloss>

A chat server over the Deadlock data lake. Ask questions in plain English and get answers
from read-only DuckDB queries against the DuckLake catalog at `data.deadlock-api.com`.
Every query the model runs is shown under its reply.

Stack: Zig server (std.http), DuckDB via its C API (in-memory, one database per request),
vanilla JavaScript and CSS frontend embedded into the binary.

## Run locally

```sh
mise install                                # Zig 0.14.1, plus DuckDB 2.0.0 via the postinstall hook
mise run run                                # PORT defaults to 8080
```

`mise.toml` pins the toolchain. The `postinstall` hook runs `scripts/fetch-duckdb.sh`, which
downloads the DuckDB C library into `vendor/duckdb/` (skipped if already present). Tasks:
`build`, `test`, `run`, `fetch-duckdb`, `docker`.

Open http://localhost:8080. Without an API key the chat is disabled, but `/sql` still works:

```
/sql SELECT hero_id, count(*) AS games FROM lake.match_player_latest
     WHERE match_id BETWEEN 105000000 AND 105100000 GROUP BY ALL ORDER BY games DESC
/tables                                     # list lake tables and columns
```

Tests: `mise run test`.

## Configuration

Local values go in `.env` (git-ignored); `mise` loads it for every task. The full list of variables,
with defaults and what each one is for, is in [docs/DEPLOY.md](docs/DEPLOY.md#environment).

## Security

User text is never spliced into SQL. Anything that reaches DuckDB goes through these layers:

1. **Parser check.** `json_serialize_sql` turns the query into an AST. It must be exactly one
   `SELECT` (or set operation). `sql_guard.zig` rejects anything else.
2. **Table and function rules.** Base tables must come from `lake`. Table functions
   (`read_csv`, `glob`, URL literals in `FROM`, ...) are rejected, and `getenv` and similar
   scalar functions are denied by name.
3. **Statement kind.** DuckDB's own prepared-statement type must be `SELECT`.
4. **Session lockdown.** The catalog is attached `READ_ONLY`. Local filesystem access is
   disabled, and configuration is locked (`lock_configuration`) before any query runs.
   Remote reads stay on because the lake's data files are HTTPS.
5. **Limits.** One private in-memory DuckDB per request, 1 GB memory cap, 30 s query timeout,
   200 rows returned to the UI (50 to the model), at most 4 concurrent chats.

The model only sees the schema and results it asks for. The API key is read once at startup
and never sent to the browser.

## Deploy

See [docs/DEPLOY.md](docs/DEPLOY.md) for once and Docker deployment, and for connecting the Discord bot.

## Docker (summary)

```sh
docker build -t totenschloss .
docker run --rm -p 8080:80 --env-file .env -v totenschloss-data:/storage totenschloss
```

The image meets the once requirements:

- serves HTTP on port 80 (`PORT=80`)
- `GET /up` returns `200 ok`
- persistent data in `/storage` (the volume is included in backups)
- no `SECRET_KEY_BASE`, SMTP or hostname configuration needed; pass `INFERENCE_API_KEY` (or `ANTHROPIC_API_KEY`) through `--env-file`; `.env` is never copied into the image

## Layout

```
.twig.toml          Twig view configuration (tabs, presentation, scripts)
src/main.zig        entry point and startup
src/server.zig      HTTP routes, admission control, chat endpoint
src/chat.zig        agent loop: model <-> describe_tables / run_sql tools
src/llm.zig         Anthropic Messages API client (tool use)
src/session.zig     per-request DuckDB session: attach, lockdown, timeout, results
src/sql_guard.zig   AST-based query guard and its tests
src/duckdb.zig      DuckDB C API wrapper
src/web/            index.html, app.js, style.css (embedded at build time)
```
