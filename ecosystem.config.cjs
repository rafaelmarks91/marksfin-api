module.exports = {
  apps: [
    {
      name: 'marksfin-api',
      script: 'dist/server.js',
      instances: 1,
      exec_mode: 'fork',
      autorestart: true,
      max_memory_restart: process.env.PM2_MAX_MEMORY || '512M',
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
