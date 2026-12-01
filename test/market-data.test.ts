import { deflateRawSync } from 'node:zlib';
import { describe, expect, it, vi } from 'vitest';
import {
  dailyCotahistFileName,
  downloadDailyCotahist,
} from '../src/jobs/market-data/b3-cotahist-source.js';
import { parseCotahist, unitPriceFromCotahist } from '../src/jobs/market-data/cotahist.js';
import {
  defaultRange,
  updateB3Prices,
  weekdaysBetween,
} from '../src/jobs/market-data/update-b3-prices.js';
import { readZipEntries } from '../src/jobs/market-data/zip.js';

/** Monta uma linha COTAHIST de 245 posições com os campos que o leitor usa. */
function cotahistLine(fields: {
  date: string;
  code: string;
  bdi?: string;
  marketType?: string;
  lastPrice: string;
  factor?: string;
  isin?: string;
}): string {
  const line = Array.from({ length: 245 }, () => ' ');
  const put = (start: number, value: string) => {
    for (let index = 0; index < value.length; index += 1)
      line[start - 1 + index] = value[index] ?? ' ';
  };
  put(1, '01');
  put(3, fields.date.replaceAll('-', ''));
  put(11, fields.bdi ?? '02');
  put(13, fields.code.padEnd(12, ' '));
  put(25, fields.marketType ?? '010');
  put(109, fields.lastPrice.padStart(13, '0'));
  put(211, (fields.factor ?? '1').padStart(7, '0'));
  put(231, (fields.isin ?? 'BRPETRACNPR6').padEnd(12, ' '));
  return line.join('');
}

/** ZIP de uma entrada, deflate, no formato que a B3 publica. */
function zipOf(name: string, content: Buffer): Buffer {
  const compressed = deflateRawSync(content);
  const nameBuffer = Buffer.from(name);
  const local = Buffer.alloc(30);
  local.writeUInt32LE(0x04034b50, 0);
  local.writeUInt16LE(20, 4);
  local.writeUInt16LE(8, 8);
  local.writeUInt32LE(compressed.length, 18);
  local.writeUInt32LE(content.length, 22);
  local.writeUInt16LE(nameBuffer.length, 26);
  const central = Buffer.alloc(46);
  central.writeUInt32LE(0x02014b50, 0);
  central.writeUInt16LE(8, 10);
  central.writeUInt32LE(compressed.length, 20);
  central.writeUInt32LE(content.length, 24);
  central.writeUInt16LE(nameBuffer.length, 28);
  central.writeUInt32LE(0, 42);
  const centralOffset = local.length + nameBuffer.length + compressed.length;
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(1, 8);
  end.writeUInt16LE(1, 10);
  end.writeUInt32LE(central.length + nameBuffer.length, 12);
  end.writeUInt32LE(centralOffset, 16);
  return Buffer.concat([local, nameBuffer, compressed, central, nameBuffer, end]);
}

describe('unitPriceFromCotahist', () => {
  it('reads two implied decimals and divides by the quote factor without floating point', () => {
    expect(unitPriceFromCotahist('0000000003742', '0000001')).toBe('37.42');
    expect(unitPriceFromCotahist('0000000003700', '0000001')).toBe('37');
    expect(unitPriceFromCotahist('0000000001234', '0001000')).toBe('0.01234');
    expect(unitPriceFromCotahist('0000000000001', '0001000')).toBe('0.00001');
  });
});

describe('parseCotahist', () => {
  it('keeps only spot-market quotes and ignores header/trailer records', () => {
    const text = [
      `00COTAHIST.2026BOVESPA 20261125${' '.repeat(214)}`,
      cotahistLine({ date: '2026-11-25', code: 'PETR4', lastPrice: '3742' }),
      cotahistLine({ date: '2026-11-25', code: 'PETR4F', marketType: '020', lastPrice: '3743' }),
      cotahistLine({
        date: '2026-11-25',
        code: 'HGLG11',
        bdi: '12',
        lastPrice: '15890',
        isin: 'BRHGLGCTF004',
      }),
      `99COTAHIST.2026BOVESPA 20261125${' '.repeat(214)}`,
    ].join('\r\n');

    expect(parseCotahist(text)).toEqual([
      {
        date: '2026-11-25',
        code: 'PETR4',
        bdi: '02',
        marketType: '010',
        isin: 'BRPETRACNPR6',
        close: '37.42',
      },
      {
        date: '2026-11-25',
        code: 'HGLG11',
        bdi: '12',
        marketType: '010',
        isin: 'BRHGLGCTF004',
        close: '158.9',
      },
    ]);
  });
});

describe('readZipEntries', () => {
  it('extracts a deflated entry', () => {
    const content = Buffer.from('conteúdo de teste', 'latin1');
    const [entry] = readZipEntries(zipOf('COTAHIST_D25112026.TXT', content));

    expect(entry?.name).toBe('COTAHIST_D25112026.TXT');
    expect(entry?.data.equals(content)).toBe(true);
  });

  it('rejects a buffer that is not a zip', () => {
    expect(() => readZipEntries(Buffer.from('<html>nao e zip</html>'))).toThrow(/ZIP inválido/);
  });
});

describe('downloadDailyCotahist', () => {
  it('builds the B3 daily file name', () => {
    expect(dailyCotahistFileName('2026-11-05')).toBe('COTAHIST_D05112026.ZIP');
  });

  it('returns the text of the zipped file', async () => {
    const line = cotahistLine({ date: '2026-11-25', code: 'PETR4', lastPrice: '3742' });
    const fetchMock = vi.fn(
      async () => new Response(zipOf('COTAHIST_D25112026.TXT', Buffer.from(line, 'latin1'))),
    );

    const text = await downloadDailyCotahist('2026-11-25', fetchMock as unknown as typeof fetch);

    expect(text).toBe(line);
    expect(fetchMock).toHaveBeenCalledWith(
      'https://bvmf.bmfbovespa.com.br/InstDados/SerHist/COTAHIST_D25112026.ZIP',
      expect.objectContaining({ headers: { 'User-Agent': 'marksfin-jobs' } }),
    );
  });

  it('treats 404 and HTML responses as "no trading session"', async () => {
    const notFound = vi.fn(async () => new Response('', { status: 404 }));
    const html = vi.fn(async () => new Response('<html>Pregão não encontrado</html>'));

    expect(
      await downloadDailyCotahist('2026-11-22', notFound as unknown as typeof fetch),
    ).toBeNull();
    expect(await downloadDailyCotahist('2026-11-22', html as unknown as typeof fetch)).toBeNull();
  });

  it('fails loudly on server errors', async () => {
    const failing = vi.fn(async () => new Response('', { status: 503 }));

    await expect(
      downloadDailyCotahist('2026-11-25', failing as unknown as typeof fetch),
    ).rejects.toThrow(/503/);
  });
});

describe('janela de datas', () => {
  it('skips weekends', () => {
    expect(weekdaysBetween('2026-11-20', '2026-11-24')).toEqual([
      '2026-11-20',
      '2026-11-23',
      '2026-11-24',
    ]);
  });

  it('starts the day after the oldest last price, capped at the lookback window', () => {
    const asset = (lastPriceDate: string | null) => ({
      assetId: 'a',
      code: 'X',
      firstTradeDate: null,
      lastPriceDate,
    });

    expect(defaultRange([asset('2026-11-20'), asset('2026-11-24')], '2026-11-25')).toEqual({
      from: '2026-11-21',
      to: '2026-11-25',
    });
    expect(defaultRange([asset(null)], '2026-11-25')).toEqual({
      from: '2026-11-15',
      to: '2026-11-25',
    });
    expect(defaultRange([asset('2026-11-25')], '2026-11-25')).toEqual({
      from: '2026-11-25',
      to: '2026-11-25',
    });
  });
});

describe('updateB3Prices', () => {
  it('saves only the quotes of monitored assets, through the PBD', async () => {
    const executePbd = vi.fn(async (input: { pbd_id: string; prices?: unknown[] }) => {
      if (input.pbd_id === 'cotacoes_ativos_monitorados') {
        return {
          success: true,
          code: 'SUCCESS',
          message: '',
          errors: [],
          meta: {},
          durationMs: 1,
          data: {
            assets: [
              {
                asset_id: 'a',
                code: 'PETR4',
                first_trade_date: '2026-01-02',
                last_price_date: '2026-11-24',
              },
            ],
          },
        };
      }
      return {
        success: true,
        code: 'SUCCESS',
        message: '',
        errors: [],
        meta: {},
        durationMs: 1,
        data: { saved: input.prices?.length ?? 0, ignored: 0 },
      };
    });
    const download = vi.fn(async () =>
      [
        cotahistLine({ date: '2026-11-25', code: 'PETR4', lastPrice: '3742' }),
        cotahistLine({ date: '2026-11-25', code: 'VALE3', lastPrice: '6100' }),
      ].join('\n'),
    );

    const result = await updateB3Prices(
      { executePbd: executePbd as never, download, log: () => undefined },
      { today: '2026-11-25' },
    );

    expect(download).toHaveBeenCalledTimes(1);
    expect(download).toHaveBeenCalledWith('2026-11-25');
    expect(executePbd).toHaveBeenLastCalledWith({
      pbd_id: 'cotacoes_gravar',
      price_source: 'B3_COTAHIST',
      prices: [{ code: 'PETR4', date: '2026-11-25', close: '37.42' }],
    });
    expect(result.saved).toBe(1);
    expect(result.withoutPrice).toEqual([]);
  });

  it('does not download anything when no B3 asset is held', async () => {
    const executePbd = vi.fn(async () => ({
      success: true,
      code: 'SUCCESS',
      message: '',
      errors: [],
      meta: {},
      durationMs: 1,
      data: { assets: [] },
    }));
    const download = vi.fn();

    await updateB3Prices(
      { executePbd: executePbd as never, download, log: () => undefined },
      { today: '2026-11-25' },
    );

    expect(download).not.toHaveBeenCalled();
  });
});
