import type { PbdInput, ProcedureEnvelope } from '../../database/stored-procedure.executor.js';
import type { CotahistQuote } from './cotahist.js';
import { parseCotahist } from './cotahist.js';

type ExecutePbd = <T>(input: PbdInput) => Promise<ProcedureEnvelope<T>>;

export interface MonitoredAsset {
  assetId: string;
  code: string;
  firstTradeDate: string | null;
  lastPriceDate: string | null;
}

export interface UpdateB3PricesDeps {
  executePbd: ExecutePbd;
  download: (date: string) => Promise<string | null>;
  log: (message: string) => void;
}

export interface UpdateB3PricesResult {
  monitored: number;
  filesFound: string[];
  filesMissing: string[];
  saved: number;
  ignored: number;
  withoutPrice: string[];
}

const BATCH_SIZE = 500;

function addDays(date: string, days: number): string {
  const value = new Date(`${date}T00:00:00Z`);
  value.setUTCDate(value.getUTCDate() + days);
  return value.toISOString().slice(0, 10);
}

/** Dias de semana entre duas datas (inclusive). Feriados aparecem e são pulados pelo 404. */
export function weekdaysBetween(from: string, to: string): string[] {
  const days: string[] = [];
  for (let day = from; day <= to; day = addDays(day, 1)) {
    const weekday = new Date(`${day}T00:00:00Z`).getUTCDay();
    if (weekday !== 0 && weekday !== 6) days.push(day);
  }
  return days;
}

/**
 * Janela padrão: do dia seguinte ao preço mais antigo entre os "últimos preços" dos ativos até
 * hoje, limitada a `maxLookbackDays`. Um ativo novo sem histórico recebe o preço mais recente;
 * o histórico anterior fica para uma execução manual com --from (backfill).
 */
export function defaultRange(
  assets: MonitoredAsset[],
  today: string,
  maxLookbackDays = 10,
): { from: string; to: string } {
  const floor = addDays(today, -maxLookbackDays);
  const needed = assets.map((asset) =>
    asset.lastPriceDate ? addDays(asset.lastPriceDate, 1) : floor,
  );
  const earliest = needed.length ? needed.reduce((min, day) => (day < min ? day : min)) : today;
  return { from: earliest < floor ? floor : earliest > today ? today : earliest, to: today };
}

function chunk<T>(items: T[], size: number): T[][] {
  const chunks: T[][] = [];
  for (let index = 0; index < items.length; index += size)
    chunks.push(items.slice(index, index + size));
  return chunks;
}

/**
 * Busca os fechamentos da B3 para os ativos globais que estão em alguma carteira e grava via
 * `cotacoes_gravar`. Idempotente: rodar de novo no mesmo dia só regrava os mesmos preços.
 */
export async function updateB3Prices(
  deps: UpdateB3PricesDeps,
  options: { today: string; from?: string; to?: string },
): Promise<UpdateB3PricesResult> {
  const monitoredEnvelope = await deps.executePbd<{
    assets: Array<{
      asset_id: string;
      code: string;
      first_trade_date: string | null;
      last_price_date: string | null;
    }>;
  }>({ pbd_id: 'cotacoes_ativos_monitorados', price_source: 'B3_COTAHIST' });

  const assets: MonitoredAsset[] = (monitoredEnvelope.data.assets ?? []).map((asset) => ({
    assetId: asset.asset_id,
    code: asset.code,
    firstTradeDate: asset.first_trade_date,
    lastPriceDate: asset.last_price_date,
  }));

  const result: UpdateB3PricesResult = {
    monitored: assets.length,
    filesFound: [],
    filesMissing: [],
    saved: 0,
    ignored: 0,
    withoutPrice: [],
  };

  if (assets.length === 0) {
    deps.log('Nenhum ativo da B3 em carteira — nada a buscar.');
    return result;
  }

  const fallback = defaultRange(assets, options.today);
  const from = options.from ?? fallback.from;
  const to = options.to ?? fallback.to;
  const codes = new Set(assets.map((asset) => asset.code));
  const pricedCodes = new Set<string>();

  deps.log(`Buscando fechamentos de ${assets.length} ativo(s) entre ${from} e ${to}.`);

  for (const day of weekdaysBetween(from, to)) {
    const text = await deps.download(day);
    if (text === null) {
      result.filesMissing.push(day);
      continue;
    }
    result.filesFound.push(day);

    const quotes: CotahistQuote[] = parseCotahist(text).filter((quote) => codes.has(quote.code));
    for (const quote of quotes) pricedCodes.add(quote.code);

    for (const batch of chunk(quotes, BATCH_SIZE)) {
      const saved = await deps.executePbd<{ saved: number; ignored: number }>({
        pbd_id: 'cotacoes_gravar',
        price_source: 'B3_COTAHIST',
        prices: batch.map((quote) => ({ code: quote.code, date: quote.date, close: quote.close })),
      });
      result.saved += Number(saved.data.saved ?? 0);
      result.ignored += Number(saved.data.ignored ?? 0);
    }
  }

  result.withoutPrice = assets
    .filter((asset) => !asset.lastPriceDate && !pricedCodes.has(asset.code))
    .map((asset) => asset.code);

  deps.log(
    `Arquivos: ${result.filesFound.length} encontrados, ${result.filesMissing.length} sem pregão/indisponíveis. ` +
      `Preços gravados: ${result.saved}.`,
  );
  if (result.withoutPrice.length) {
    deps.log(
      `Sem nenhum preço ainda: ${result.withoutPrice.join(', ')}. Confira o código ou rode com --from para buscar o histórico.`,
    );
  }

  return result;
}
