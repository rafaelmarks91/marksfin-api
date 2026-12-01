import { closePool } from '../database/pool.js';
import { runPaymentReminders } from './paymentReminders.js';

/**
 * Roda os lembretes de pagamento uma vez, fora do agendador: `npm run reminders:run`.
 * `--date=AAAA-MM-DD` simula outro dia (útil pra testar).
 */
async function main(): Promise<void> {
  const dateArg = process.argv.find((arg) => arg.startsWith('--date='))?.slice('--date='.length);
  if (dateArg && !/^\d{4}-\d{2}-\d{2}$/.test(dateArg)) {
    console.error('Use --date=AAAA-MM-DD');
    process.exitCode = 1;
    return;
  }

  const logger = {
    info: (obj: object, msg: string) => console.info(msg, obj),
    warn: (obj: object, msg: string) => console.warn(msg, obj),
    error: (obj: object, msg: string) => console.error(msg, obj),
  };

  try {
    await runPaymentReminders(logger, dateArg);
  } finally {
    await closePool();
  }
}

void main();
