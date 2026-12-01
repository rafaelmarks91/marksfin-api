import { env } from './shared/env.js';
import { buildApp } from './app.js';
import { startPaymentReminderScheduler } from './jobs/paymentReminders.js';

async function main() {
  const fastify = buildApp();

  if (env.REMINDERS_ENABLED) {
    const stopReminders = startPaymentReminderScheduler(fastify.log);
    fastify.addHook('onClose', async () => stopReminders());
  }

  // PM2 manda SIGINT no reload/stop: termina as requisições em andamento, para o agendador
  // (hook onClose) e fecha o pool antes de sair.
  let closing = false;
  for (const signal of ['SIGINT', 'SIGTERM'] as const) {
    process.once(signal, () => {
      if (closing) return;
      closing = true;
      fastify.log.info({ signal }, 'encerrando a API');
      fastify.close().then(
        () => process.exit(0),
        (error) => {
          fastify.log.error(error);
          process.exit(1);
        },
      );
    });
  }

  try {
    await fastify.listen({ port: env.PORT, host: env.HOST });
    fastify.log.info(`MarksFin API listening on http://${env.HOST}:${env.PORT}`);
  } catch (error) {
    fastify.log.error(error);
    process.exit(1);
  }
}

main();
