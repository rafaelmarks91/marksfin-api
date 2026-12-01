/**
 * Leitor do arquivo de cotações históricas da B3 (COTAHIST). Registro de largura fixa com 245
 * posições, texto ISO-8859-1. Posições conforme o "Layout do arquivo de cotações históricas"
 * publicado pela B3 (SeriesHistoricas_Layout.pdf) — conferir com um arquivo real antes de
 * colocar a rotina em produção.
 */

export interface CotahistQuote {
  /** Data do pregão, YYYY-MM-DD. */
  date: string;
  /** Código de negociação (PETR4, HGLG11...). */
  code: string;
  /** Código BDI (02 lote padrão, 12 FII, 14 cert. invest./ETF...). */
  bdi: string;
  /** Tipo de mercado (010 = à vista). */
  marketType: string;
  isin: string;
  /** Fechamento por unidade (já dividido pelo fator de cotação), string decimal com até 8 casas. */
  close: string;
}

/** Campo do layout: posição inicial e final, base 1, inclusivas — como no PDF da B3. */
const FIELD = {
  recordType: [1, 2],
  date: [3, 10],
  bdi: [11, 12],
  code: [13, 24],
  marketType: [25, 27],
  lastPrice: [109, 121],
  quoteFactor: [211, 217],
  isin: [231, 242],
} as const satisfies Record<string, readonly [number, number]>;

const QUOTE_RECORD = '01';
export const SPOT_MARKET = '010';

function field(line: string, [start, end]: readonly [number, number]): string {
  return line.slice(start - 1, end);
}

/**
 * Converte o preço do arquivo (inteiro com 2 casas implícitas) para preço por unidade,
 * dividindo pelo fator de cotação (1 = por unidade, 1000 = por lote de mil). Usa BigInt para
 * não passar por ponto flutuante. Arredonda na 8ª casa (meio para cima).
 */
export function unitPriceFromCotahist(rawPrice: string, rawFactor: string): string {
  const cents = BigInt(rawPrice.trim() || '0');
  const factor = BigInt(rawFactor.trim() || '1') || 1n;
  const scale = 10n ** 8n;
  const divisor = 100n * factor;
  const scaled = (cents * scale * 2n + divisor) / (divisor * 2n);
  const integerPart = scaled / scale;
  const fraction = (scaled % scale).toString().padStart(8, '0').replace(/0+$/, '');
  return fraction ? `${integerPart}.${fraction}` : integerPart.toString();
}

/** Lê os registros de cotação (tipo 01). Por padrão só o mercado à vista. */
export function parseCotahist(
  text: string,
  options: { marketTypes?: ReadonlySet<string> } = {},
): CotahistQuote[] {
  const marketTypes = options.marketTypes ?? new Set([SPOT_MARKET]);
  const quotes: CotahistQuote[] = [];

  for (const rawLine of text.split(/\r?\n/)) {
    if (rawLine.length < 245 || field(rawLine, FIELD.recordType) !== QUOTE_RECORD) continue;

    const marketType = field(rawLine, FIELD.marketType);
    if (!marketTypes.has(marketType)) continue;

    const rawDate = field(rawLine, FIELD.date);
    quotes.push({
      date: `${rawDate.slice(0, 4)}-${rawDate.slice(4, 6)}-${rawDate.slice(6, 8)}`,
      code: field(rawLine, FIELD.code).trim(),
      bdi: field(rawLine, FIELD.bdi),
      marketType,
      isin: field(rawLine, FIELD.isin).trim(),
      close: unitPriceFromCotahist(
        field(rawLine, FIELD.lastPrice),
        field(rawLine, FIELD.quoteFactor),
      ),
    });
  }

  return quotes;
}
