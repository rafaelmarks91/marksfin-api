import { describe, expect, it } from 'vitest';
import { camelizeProcedureData } from '../src/shared/case.js';

describe('camelizeProcedureData', () => {
  it('converts keys deeply and turns 0/1 flags into booleans', () => {
    const result = camelizeProcedureData({
      positions: [
        { asset_id: 'a', price_stale: 1, is_global: 0, accounts: [{ account_name: 'XP' }] },
      ],
    });

    expect(result).toEqual({
      positions: [
        { assetId: 'a', priceStale: true, isGlobal: false, accounts: [{ accountName: 'XP' }] },
      ],
    });
  });

  it('also accepts "0"/"1" flags, as MariaDB serializes procedure variables', () => {
    expect(camelizeProcedureData({ price_stale: '0', created: '1' })).toEqual({
      priceStale: false,
      created: true,
    });
  });

  it('parses nested JSON that MariaDB returned as an escaped string', () => {
    const result = camelizeProcedureData({
      positions: '[{"asset_id":"a","accounts":"[{\\"account_id\\":\\"b\\"}]"}]',
      next_cursor: null,
    });

    expect(result).toEqual({
      positions: [{ assetId: 'a', accounts: [{ accountId: 'b' }] }],
      nextCursor: null,
    });
  });

  it('leaves free-text fields untouched even when they look like JSON', () => {
    expect(camelizeProcedureData({ notes: '[nota]' })).toEqual({ notes: '[nota]' });
  });
});
