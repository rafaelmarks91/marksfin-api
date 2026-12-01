import { closePool } from '../database/pool.js';
import { executePbd } from '../database/stored-procedure.executor.js';
import { isCalendarDate, todayInTimeZone } from '../shared/dates.js';
import { downloadDailyCotahist } from './market-data/b3-cotahist-source.js';
import { updateB3Prices } from './market-data/update-b3-prices.js';

/**
 * Rotina de cotações (processo `marksfin-jobs` no PM2, ver ecosystem.config.cjs).
 *
 *   npm run jobs:cotacoes                                  # janela automática (últimos dias)
 *   npm run jobs:cotacoes -- --from=2026-01-02 --to=2026-11-25   # histórico (backfill)
 */

function readArg(name: string): string | undefined {
  const prefix = `--${name}=`;
  const value = process.argv.find((arg) => arg.startsWith(prefix))?.slice(prefix.length);
  if (value !== undefined && !isCalendarDate(value)) {
    throw new Error(`--${name} precisa ser uma data AAAA-MM-DD (recebido: ${value}).`);
  }
  return value;
}

async function main(): Promise<void> {
  const from = readArg('from');
  const to = readArg('to');
  const startedAt = Date.now();

  await updateB3Prices(
    {
      executePbd: (input) => executePbd(input),
      download: (date) => downloadDailyCotahist(date),
      log: (message) => console.info(`[cotacoes-b3] ${message}`),
    },
    { today: todayInTimeZone(), from, to },
  );

  console.info(`[cotacoes-b3] Concluído em ${Math.round((Date.now() - startedAt) / 1000)}s.`);
}

main()
  .catch((error: unknown) => {
    console.error('[cotacoes-b3] Falhou:', error);
    process.exitCode = 1;
  })
  .finally(async () => {
    await closePool().catch(() => undefined);
  });
