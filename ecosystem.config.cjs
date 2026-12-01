// PM2 em produção: `npm run deploy` (ver scripts/deploy.sh). O processo lê o mesmo `.env`
// da raiz; HOST/PORT saem dele (padrão 127.0.0.1:3333 — só o Apache local alcança a API).
require('dotenv').config({ path: `${__dirname}/.env`, quiet: true });

module.exports = {
  apps: [
    {
      name: 'marksfin-api',
      cwd: __dirname,
      script: 'dist/server.js',
      // Uma instância só: o agendador de lembretes/recorrências roda dentro do processo, e
      // mais instâncias gerariam o mesmo trabalho em dobro.
      instances: 1,
      exec_mode: 'fork',
      autorestart: true,
      max_memory_restart: process.env.PM2_MAX_MEMORY || '512M',
      // Tempo para o Fastify terminar as requisições em andamento antes do SIGKILL.
      kill_timeout: 10000,
      env: {
        NODE_ENV: 'production',
        HOST: process.env.HOST || '127.0.0.1',
        PORT: process.env.PORT || 3333,
      },
      out_file: './logs/pm2-out.log',
      error_file: './logs/pm2-error.log',
      merge_logs: true,
      time: true,
    },
    {
      // Rotina de cotações (MODULO-INVESTIMENTOS.md §7). Roda e termina: o PM2 só a reinicia no
      // horário do cron (21h e 7h em dias úteis, horário do servidor), nunca em loop.
      name: 'marksfin-jobs',
      cwd: __dirname,
      script: 'dist/jobs/run-market-data.js',
      instances: 1,
      exec_mode: 'fork',
      autorestart: false,
      cron_restart: '0 7,21 * * 1-5',
      env: {
        NODE_ENV: 'production',
      },
      out_file: './logs/pm2-jobs-out.log',
      error_file: './logs/pm2-jobs-error.log',
      merge_logs: true,
      time: true,
    },
  ],
};
