import { readZipEntries } from './zip.js';

/**
 * Arquivo diário de cotações históricas da B3. Publicado em dias de pregão, depois do
 * fechamento. Endereço indicado na página "Cotações históricas" da B3.
 */
const BASE_URL = 'https://bvmf.bmfbovespa.com.br/InstDados/SerHist';

/** YYYY-MM-DD → COTAHIST_DDDMMAAAA.ZIP (ex.: 2026-11-25 → COTAHIST_D25112026.ZIP). */
export function dailyCotahistFileName(date: string): string {
  const [year, month, day] = date.split('-');
  return `COTAHIST_D${day}${month}${year}.ZIP`;
}

export function dailyCotahistUrl(date: string): string {
  return `${BASE_URL}/${dailyCotahistFileName(date)}`;
}

/**
 * Baixa e descompacta o arquivo do dia. Devolve null quando não há arquivo (feriado, fim de
 * semana ou ainda não publicado) — situação normal, não erro.
 */
export async function downloadDailyCotahist(
  date: string,
  fetchImpl: typeof fetch = fetch,
): Promise<string | null> {
  const response = await fetchImpl(dailyCotahistUrl(date), {
    headers: { 'User-Agent': 'marksfin-jobs' },
    signal: AbortSignal.timeout(60_000),
  });

  if (response.status === 404) return null;
  if (!response.ok) {
    throw new Error(`B3 respondeu ${response.status} ao baixar ${dailyCotahistFileName(date)}.`);
  }

  const buffer = Buffer.from(await response.arrayBuffer());
  // Sem pregão, a B3 às vezes responde 200 com uma página HTML em vez do ZIP.
  if (buffer.length < 4 || buffer.readUInt32LE(0) !== 0x04034b50) return null;

  const entry = readZipEntries(buffer).find((item) => item.name.toUpperCase().endsWith('.TXT'));
  if (!entry) throw new Error(`${dailyCotahistFileName(date)} não contém o arquivo .TXT.`);
  return entry.data.toString('latin1');
}
