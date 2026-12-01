#!/usr/bin/env bash
# Build e subida da API com PM2, no servidor de produção (Apache → 127.0.0.1:PORT).
#
#   npm run deploy                     # instala, compila, migra e (re)carrega no PM2
#   npm run deploy -- --pull           # antes de tudo, `git pull --ff-only`
#   npm run deploy -- --skip-migrate   # não roda as migrações
#   npm run deploy -- --skip-install   # pula o `npm ci` (dependências já instaladas)
#
# Pré-requisitos no servidor: Node >= 24 (ver .nvmrc), PM2 global (`npm i -g pm2`) e um `.env`
# de produção na raiz do projeto (modelo em `.env.production.example`).
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="marksfin-api"
PULL=false
MIGRATE=true
INSTALL=true

for arg in "$@"; do
  case "$arg" in
    --pull) PULL=true ;;
    --skip-migrate) MIGRATE=false ;;
    --skip-install) INSTALL=false ;;
    *) echo "Opção desconhecida: $arg" >&2; exit 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$1"; }

[ -f .env ] || { echo "Falta o .env de produção (copie .env.production.example e preencha)." >&2; exit 1; }
command -v pm2 >/dev/null 2>&1 || { echo "PM2 não encontrado. Instale com: npm i -g pm2" >&2; exit 1; }

NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]')"
[ "$NODE_MAJOR" -ge 24 ] || { echo "Node $(node -v) encontrado; a API precisa do Node >= 24." >&2; exit 1; }

if ! grep -qE '^NODE_ENV=production' .env; then
  echo "Aviso: o .env não tem NODE_ENV=production (o PM2 força production mesmo assim)." >&2
fi

if $PULL; then
  step "Atualizando o código (git pull --ff-only)"
  git pull --ff-only
fi

if $INSTALL; then
  # Instala também as devDependencies: o build usa o TypeScript.
  step "Instalando dependências (npm ci)"
  npm ci --no-audit --no-fund
fi

step "Compilando (npm run build)"
npm run build

if $MIGRATE; then
  step "Aplicando migrações"
  npm run db:migrate:prod
fi

mkdir -p logs

step "Subindo no PM2"
pm2 startOrReload ecosystem.config.cjs --update-env
pm2 save

PORT="$(grep -E '^PORT=' .env | tail -1 | cut -d= -f2- | tr -d '"'"'"' ')"
PORT="${PORT:-3333}"
HEALTH_URL="http://127.0.0.1:${PORT}/api/v1/health"

step "Verificando ${HEALTH_URL}"
for _ in $(seq 1 15); do
  if curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then
    echo "API no ar."
    pm2 status "$APP_NAME"
    exit 0
  fi
  sleep 1
done

echo "A API não respondeu em ${HEALTH_URL}. Últimas linhas do log:" >&2
pm2 logs "$APP_NAME" --lines 40 --nostream >&2 || true
exit 1
