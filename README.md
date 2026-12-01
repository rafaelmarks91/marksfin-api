# marksfin-api

Backend API for **MarksFin**, a personal-finance web app.

This repository holds only the backend (Marco 0 / Fundação): a Fastify + TypeScript HTTP API,
MariaDB (no ORM — all business logic lives in stored procedures, see
[architecture-decisions.md](./architecture-decisions.md)), Zod validation, and Vitest tests.

This is a polyrepo setup. The sibling repo `marksfin-app` holds the frontend, product docs, and
brand kit.

## Prerequisites

- Node.js (see `.nvmrc` for the pinned version)
- Docker (for running the local MariaDB database)

## Running locally

```bash
docker compose up -d
cp .env.example .env
npm install
npm run db:migrate
npm run dev
```

The API will listen on the port configured in `.env` (default `3333`), with routes mounted
under `/api/v1`. `npm run db:migrate` applies the versioned `.sql` files in
`src/database/migrations/` in order (schema, then the PBD executor infrastructure) — see
[backend-backlog.md](./backend-backlog.md) for which stored procedures still need to be written.

The `marksfin` database itself must exist before the first migration — it's a one-time step,
not part of the migration runner:

```sql
CREATE DATABASE marksfin CHARACTER SET utf8mb4;
```

Don't add an explicit `COLLATE` here — let it inherit the server's default. Stored procedure
local variables always use the server's default collation regardless of the database's, so
pinning a different one on the database causes `Illegal mix of collations` errors the moment a
procedure compares a variable against a table column (hit and fixed while validating this
migration against the shared server — see the commit history). `docker-compose.yml`'s MariaDB
image already creates the database this way via `MARIADB_DATABASE`, so local dev is unaffected.

### PBD gotchas (MariaDB JSON)

Found and fixed while wiring the first real HTTP routes against `0005_pbd_financeiro.sql` —
worth knowing before writing the next PBD:

- **Embedding a JSON variable inside `JSON_OBJECT()` stringifies it.** MariaDB's `JSON` type is
  just `LONGTEXT` under the hood (unlike MySQL's binary JSON type), so
  `JSON_OBJECT('items', v_items)` where `v_items` was built with `JSON_ARRAYAGG` renders as
  `"items": "[{...}]"` (a JSON string holding JSON text) instead of `"items": [{...}]`. Always
  wrap it: `JSON_OBJECT('items', JSON_EXTRACT(v_items, '$'))`. This affected every existing
  listing procedure (`auth_login`, `auth_me`, `admin_usuarios_listar`, `admin_convites_listar`)
  and has been fixed in place.
- **`JSON_UNQUOTE(JSON_EXTRACT(payload, '$.optional_field'))` never returns SQL `NULL` when the
  caller sends an explicit JSON `null`** (as opposed to omitting the key, which does return real
  `NULL`) — it returns the four-character string `'null'`. Any `IF v_field IS NULL` check
  downstream silently treats the field as present. The backend routes call
  `executePbd({..., field: value ?? null})` for every optional field, so this bites often. Fix:
  wrap every optional field with `NULLIF(..., 'null')`, e.g.
  `NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.notes')), 'null')`. Required fields (always
  sent as a real value) don't need it.
- A `BOOLEAN`/`TINYINT` column embedded directly in `JSON_OBJECT()` renders as `0`/`1`, not
  `true`/`false`. Use a comparison instead: `JSON_OBJECT('isArchived', (a.is_archived = TRUE))`.
- **A local `DECLARE`d variable (or session `@var`) of any scalar type — `INT`, `BOOLEAN`,
  `DECIMAL` — stringifies when embedded raw in `JSON_OBJECT()`**, e.g.
  `JSON_OBJECT('count', v_total)` renders `"count": "5"` instead of `"count": 5`. A **column
  reference or subquery expression doesn't have this problem** — only local variables do. Found
  in `sp_pbd_auth_login`/`auth_me`/`sessao_validar` (`is_admin` came back as the string `"1"`,
  so `toBoolean()` on the Node side never matched) and in `admin_acessos_obter`. Fix: `+ 0` for
  numbers (`v_total + 0`), `(v_flag = TRUE)` for booleans — same trick as the column case above,
  just needed on variables too.

## Scripts

- `npm run dev` — run the API in watch mode
- `npm run build` — clean `dist/`, compile TypeScript and copy the `.sql` migrations next to it
- `npm start` — run the compiled API
- `npm run deploy` — full production deploy with PM2 (see below)
- `npm run start:prod` / `restart:prod` / `stop:prod` / `logs:prod` — PM2 shortcuts
- `npm run lint` — lint the codebase
- `npm run typecheck` — type-check without emitting
- `npm test` — run the test suite
- `npm run db:migrate` — apply the `.sql` migrations (dev, via `tsx`)
- `npm run db:migrate:prod` / `db:seed-admin:prod` / `reminders:run:prod` — same commands
  running the compiled JS from `dist/` (production, no `tsx` needed)
- `npm run jobs:cotacoes` / `jobs:cotacoes:prod` — fetch B3 closing prices (COTAHIST) for assets
  held in any portfolio; `-- --from=YYYY-MM-DD --to=YYYY-MM-DD` backfills history. In production
  this runs as the `marksfin-jobs` PM2 app (cron, weekdays 07:00 and 21:00), defined in
  `ecosystem.config.cjs`

## Production: PM2 + Apache

This API is deployed the same way as the sibling `teraodonto-api` project on the shared
production server: PM2 keeps the compiled Node process alive, bound only to `127.0.0.1`, and a
local Apache vhost reverse-proxies the public domain (`marksfin.rgmtec.com.br`) to it.
`docker-compose.yml` is a local development convenience only (it just runs MariaDB) — it is
not used in production.

Ports already in use by other apps on that server: `teraodonto-api` listens on `3000` and
`teraodonto-site` on `3001`. This API uses `3333` (`PORT` in `.env`) to avoid colliding with
either.

First time on the server (Node >= 24, see `.nvmrc`):

```bash
npm i -g pm2
cp .env.production.example .env   # fill in DB, SESSION_SECRET, SMTP, OneSignal
npm run deploy
pm2 startup                       # prints the command that makes PM2 start on boot
```

Every update afterwards:

```bash
npm run deploy -- --pull
```

`scripts/deploy.sh` checks the `.env`, Node and PM2, then runs `npm ci`, `npm run build`,
`npm run db:migrate:prod`, `pm2 startOrReload` + `pm2 save`, and finally waits for
`/api/v1/health` (printing the PM2 log if it doesn't come up). Flags: `--pull`
(`git pull --ff-only` first), `--skip-migrate`, `--skip-install`.

PM2 runs a **single** instance on purpose: the payment-reminder/recurring-expense scheduler
runs inside the process. `ecosystem.config.cjs` reads the same `.env` (HOST/PORT), and a
reload is graceful — the API finishes in-flight requests on SIGINT before exiting.

CORS: `APP_ORIGIN=https://marksfin.rgmtec.com.br` (comma-separated list; add the master panel
host if it lives on another domain). With the app build and the API on the same domain the
browser doesn't even need CORS, but only the listed origins are ever answered.

Apache example (the app's `dist/` as DocumentRoot, `/api` proxied to the API):

```apache
<VirtualHost *:443>
  ServerName marksfin.rgmtec.com.br
  DocumentRoot /var/www/marksfin-app/dist

  ProxyPreserveHost On
  RequestHeader set X-Forwarded-Proto "https"
  ProxyPass /api http://127.0.0.1:3333/api
  ProxyPassReverse /api http://127.0.0.1:3333/api

  # SPA: rotas do React caem no index.html
  <Directory /var/www/marksfin-app/dist>
    FallbackResource /index.html
  </Directory>
</VirtualHost>
```

Set `HOST=127.0.0.1` in the production `.env` so the API is only reachable through the local
Apache proxy, never directly from the internet. Fastify trusts `X-Forwarded-*` only from the
loopback (`trustProxy: 'loopback'`), so `request.ip` is the real client behind Apache.
