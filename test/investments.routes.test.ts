import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import type { FastifyInstance } from 'fastify';
import { ProcedureError } from '../src/shared/errors.js';
import { hashToken } from '../src/shared/security.js';
import { SESSION_COOKIE_NAME } from '../src/plugins/auth.js';

// As rotas só falam com o banco pelo executor de PBD: simulando-o, os testes cobrem validação,
// autenticação, mapeamento de payload e de erros sem MariaDB.
vi.mock('../src/database/stored-procedure.executor.js', () => ({
  executePbd: vi.fn(),
  checkDatabaseReady: vi.fn(),
}));

const { executePbd } = await import('../src/database/stored-procedure.executor.js');
const { buildApp } = await import('../src/app.js');

const executePbdMock = vi.mocked(executePbd);

const SPACE_ID = '7f1c2a40-0d6e-4d43-9c1e-3f8f6a0b9b11';
const USER_ID = '0b8a7e8e-5a52-4c1c-8a3c-27a3e8f1c001';
const ACCOUNT_ID = '5c5d9a1e-1b9f-4e3a-9d8e-0c2b1f3a4d55';
const ASSET_ID = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d';
const OPERATION_ID = 'b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e';
const SESSION_TOKEN = 'token-de-teste';
const cookie = `${SESSION_COOKIE_NAME}=${SESSION_TOKEN}`;

function envelope(data: unknown, meta: Record<string, unknown> = {}) {
  return { success: true, code: 'SUCCESS', message: 'ok', data, errors: [], meta, durationMs: 1 };
}

/** Sessão válida para `sessao_validar`; as demais PBDs respondem pelo `handler`. */
function mockPbds(handler: (input: Record<string, unknown>) => unknown) {
  executePbdMock.mockImplementation(async (input) => {
    if (input.pbd_id === 'sessao_validar') {
      return envelope({
        user: { id: USER_ID, name: 'Rafael', email: 'r@example.com', status: 'ACTIVE' },
      });
    }
    return handler(input as Record<string, unknown>) as never;
  });
}

function pbdCalls(pbdId: string) {
  return executePbdMock.mock.calls
    .map(([input]) => input)
    .filter((input) => input.pbd_id === pbdId);
}

let app: FastifyInstance;

beforeAll(async () => {
  app = buildApp();
  await app.ready();
});

afterAll(async () => {
  await app.close();
});

beforeEach(() => {
  executePbdMock.mockReset();
});

describe('autenticação', () => {
  it('returns 401 without the session cookie and never calls a business PBD', async () => {
    const response = await app.inject({
      method: 'GET',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio`,
    });

    expect(response.statusCode).toBe(401);
    expect(response.json().error.code).toBe('SESSAO_INVALIDA');
    expect(executePbdMock).not.toHaveBeenCalled();
  });

  it('validates the session by token hash, never the raw token', async () => {
    mockPbds(() => envelope({ date: '2026-11-25', allocation: [] }));

    await app.inject({
      method: 'GET',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio`,
      headers: { cookie },
    });

    const [sessionCall] = pbdCalls('sessao_validar');
    expect(sessionCall?.token_hash).toBe(hashToken(SESSION_TOKEN));
    expect(JSON.stringify(sessionCall)).not.toContain(SESSION_TOKEN);
  });

  it('returns 401 when the session PBD rejects the token', async () => {
    executePbdMock.mockRejectedValue(
      new ProcedureError('SESSAO_INVALIDA', 'Sessao invalida ou expirada.'),
    );

    const response = await app.inject({
      method: 'GET',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio`,
      headers: { cookie },
    });

    expect(response.statusCode).toBe(401);
  });
});

describe('GET /spaces/:spaceId/portfolio/positions', () => {
  it('passes the authenticated user and space to the PBD and returns camelCase data', async () => {
    mockPbds(() =>
      envelope({
        date: '2026-11-25',
        positions: [
          {
            asset_id: ASSET_ID,
            code: 'PETR4',
            average_price: '37.42',
            price_stale: 0,
            accounts: '[{"account_id":"x","account_name":"XP","quantity":"100"}]',
          },
        ],
      }),
    );

    const response = await app.inject({
      method: 'GET',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/positions?date=2026-11-25&assetClass=STOCK`,
      headers: { cookie },
    });

    expect(response.statusCode).toBe(200);
    expect(response.json()).toEqual({
      date: '2026-11-25',
      positions: [
        {
          assetId: ASSET_ID,
          code: 'PETR4',
          averagePrice: '37.42',
          priceStale: false,
          accounts: [{ accountId: 'x', accountName: 'XP', quantity: '100' }],
        },
      ],
    });
    expect(pbdCalls('carteira_posicoes')[0]).toMatchObject({
      usuario_id: USER_ID,
      space_id: SPACE_ID,
      date: '2026-11-25',
      asset_class: 'STOCK',
    });
  });

  it('defaults the date to today so the PBD never relies on the server clock', async () => {
    mockPbds(() => envelope({ date: '2026-11-25', positions: [] }));

    await app.inject({
      method: 'GET',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/positions`,
      headers: { cookie },
    });

    expect(pbdCalls('carteira_posicoes')[0]?.date).toMatch(/^\d{4}-\d{2}-\d{2}$/);
  });

  it('rejects an invalid space id before calling the PBD', async () => {
    mockPbds(() => envelope({}));

    const response = await app.inject({
      method: 'GET',
      url: '/api/v1/spaces/nao-e-uuid/portfolio/positions',
      headers: { cookie },
    });

    expect(response.statusCode).toBe(400);
    expect(pbdCalls('carteira_posicoes')).toHaveLength(0);
  });
});

describe('POST /spaces/:spaceId/portfolio/operations', () => {
  const validBody = {
    accountId: ACCOUNT_ID,
    assetId: ASSET_ID,
    type: 'BUY',
    tradeDate: '2026-11-10',
    quantity: '100',
    unitPrice: '37.42',
    fees: '4.90',
  };

  it('creates the operation with a snake_case payload and returns 201', async () => {
    mockPbds(() =>
      envelope({ operation: { id: OPERATION_ID, asset_code: 'PETR4', gross_amount: '3742.00' } }),
    );

    const response = await app.inject({
      method: 'POST',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations`,
      headers: { cookie },
      payload: validBody,
    });

    expect(response.statusCode).toBe(201);
    expect(response.json()).toEqual({
      id: OPERATION_ID,
      assetCode: 'PETR4',
      grossAmount: '3742.00',
    });
    const [call] = pbdCalls('operacao_criar');
    expect(call).toMatchObject({
      usuario_id: USER_ID,
      space_id: SPACE_ID,
      account_id: ACCOUNT_ID,
      asset_id: ASSET_ID,
      type: 'BUY',
      trade_date: '2026-11-10',
      quantity: '100',
      unit_price: '37.42',
      fees: '4.90',
    });
    expect(call).not.toHaveProperty('notes');
  });

  it.each([
    ['quantidade zero', { quantity: '0' }],
    ['quantidade com 9 casas', { quantity: '1.123456789' }],
    ['preço negativo', { unitPrice: '-1' }],
    ['data impossível', { tradeDate: '2026-02-30' }],
    ['tipo desconhecido', { type: 'DIVIDEND' }],
    ['valor numérico em vez de string', { quantity: 100 }],
  ])('returns 400 for %s', async (_label, override) => {
    mockPbds(() => envelope({}));

    const response = await app.inject({
      method: 'POST',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations`,
      headers: { cookie },
      payload: { ...validBody, ...override },
    });

    expect(response.statusCode).toBe(400);
    expect(response.json().error.code).toBe('VALIDATION_ERROR');
    expect(pbdCalls('operacao_criar')).toHaveLength(0);
  });

  it('maps business errors from the procedure to HTTP status codes', async () => {
    mockPbds(() => {
      throw new ProcedureError('QUANTIDADE_INSUFICIENTE', 'Não há quantidade suficiente.');
    });

    const response = await app.inject({
      method: 'POST',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations`,
      headers: { cookie },
      payload: { ...validBody, type: 'SELL' },
    });

    expect(response.statusCode).toBe(422);
    expect(response.json().error.code).toBe('QUANTIDADE_INSUFICIENTE');
  });

  it('returns 403 when the procedure denies a viewer', async () => {
    mockPbds(() => {
      throw new ProcedureError('ACESSO_NEGADO', 'Apenas o proprietário pode registrar operações.');
    });

    const response = await app.inject({
      method: 'POST',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations`,
      headers: { cookie },
      payload: validBody,
    });

    expect(response.statusCode).toBe(403);
  });

  it('returns 501 while the procedure is not installed (ADR-004)', async () => {
    mockPbds(() => {
      throw new ProcedureError(
        'PBD_NAO_ENCONTRADO',
        'pbd_id nao cadastrado em sys_pbd_ctrl: operacao_criar',
      );
    });

    const response = await app.inject({
      method: 'POST',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations`,
      headers: { cookie },
      payload: validBody,
    });

    expect(response.statusCode).toBe(501);
    expect(response.json().error.code).toBe('PROCEDURE_NOT_IMPLEMENTED');
    expect(response.body).not.toContain('sys_pbd_ctrl');
  });
});

describe('PATCH e DELETE de operações', () => {
  it('sends empty strings to clear notes and settlement date', async () => {
    mockPbds(() => envelope({ operation: { id: OPERATION_ID } }));

    const response = await app.inject({
      method: 'PATCH',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations/${OPERATION_ID}`,
      headers: { cookie },
      payload: { notes: null, settlementDate: null, fees: '5.00' },
    });

    expect(response.statusCode).toBe(200);
    const [call] = pbdCalls('operacao_atualizar');
    expect(call).toMatchObject({
      operation_id: OPERATION_ID,
      notes: '',
      settlement_date: '',
      fees: '5.00',
    });
    expect(call).not.toHaveProperty('quantity');
  });

  it('rejects an empty patch', async () => {
    mockPbds(() => envelope({}));

    const response = await app.inject({
      method: 'PATCH',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations/${OPERATION_ID}`,
      headers: { cookie },
      payload: {},
    });

    expect(response.statusCode).toBe(400);
  });

  it('returns 204 on delete', async () => {
    mockPbds(() => envelope({ id: OPERATION_ID }));

    const response = await app.inject({
      method: 'DELETE',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations/${OPERATION_ID}`,
      headers: { cookie },
    });

    expect(response.statusCode).toBe(204);
    expect(response.body).toBe('');
  });
});

describe('GET /spaces/:spaceId/portfolio/operations', () => {
  it('returns an opaque cursor and accepts it back', async () => {
    mockPbds(() =>
      envelope({
        items: [{ id: OPERATION_ID }],
        next_cursor: { date: '2026-11-10', id: OPERATION_ID },
      }),
    );

    const first = await app.inject({
      method: 'GET',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations?limit=1`,
      headers: { cookie },
    });

    expect(first.statusCode).toBe(200);
    const { nextCursor } = first.json() as { nextCursor: string };
    expect(nextCursor).toEqual(expect.any(String));
    expect(nextCursor).not.toContain('2026-11-10');

    await app.inject({
      method: 'GET',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations?limit=1&cursor=${nextCursor}`,
      headers: { cookie },
    });

    expect(pbdCalls('operacoes_listar')[1]).toMatchObject({
      cursor_date: '2026-11-10',
      cursor_id: OPERATION_ID,
      limit: 1,
    });
  });

  it('rejects a tampered cursor', async () => {
    mockPbds(() => envelope({ items: [], next_cursor: null }));

    const response = await app.inject({
      method: 'GET',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/operations?cursor=nao-e-cursor`,
      headers: { cookie },
    });

    expect(response.statusCode).toBe(400);
    expect(pbdCalls('operacoes_listar')).toHaveLength(0);
  });
});

describe('POST /spaces/:spaceId/assets', () => {
  it('returns 201 for a new asset and 200 when the global asset already existed', async () => {
    mockPbds(() =>
      envelope({ asset: { id: ASSET_ID, code: 'PETR4', is_global: 1 } }, { created: 0 }),
    );

    const response = await app.inject({
      method: 'POST',
      url: `/api/v1/spaces/${SPACE_ID}/assets`,
      headers: { cookie },
      payload: { code: 'petr4', name: 'Petrobras PN', assetClass: 'STOCK' },
    });

    expect(response.statusCode).toBe(200);
    expect(response.json()).toEqual({ id: ASSET_ID, code: 'PETR4', isGlobal: true });
    expect(pbdCalls('ativo_cadastrar')[0]).toMatchObject({ code: 'PETR4', asset_class: 'STOCK' });

    mockPbds(() => envelope({ asset: { id: ASSET_ID } }, { created: 1 }));
    const created = await app.inject({
      method: 'POST',
      url: `/api/v1/spaces/${SPACE_ID}/assets`,
      headers: { cookie },
      payload: {
        code: 'CDB-BANCO-X-2028',
        name: 'CDB Banco X 2028',
        assetClass: 'FIXED_INCOME',
        indexer: 'CDI',
        indexerRate: '110',
      },
    });
    expect(created.statusCode).toBe(201);
  });
});

describe('corretoras', () => {
  it('lists brokers', async () => {
    mockPbds(() => envelope({ items: [{ id: ACCOUNT_ID, name: 'XP', profile: 'PF' }] }));

    const response = await app.inject({
      method: 'GET',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/brokers`,
      headers: { cookie },
    });

    expect(response.statusCode).toBe(200);
    expect(response.json()).toEqual([{ id: ACCOUNT_ID, name: 'XP', profile: 'PF' }]);
  });

  it('creates a broker with PF as the default profile', async () => {
    mockPbds(() => envelope({ broker: { id: ACCOUNT_ID, name: 'XP', profile: 'PF' } }));

    const response = await app.inject({
      method: 'POST',
      url: `/api/v1/spaces/${SPACE_ID}/portfolio/brokers`,
      headers: { cookie },
      payload: { name: '  XP  ' },
    });

    expect(response.statusCode).toBe(201);
    expect(pbdCalls('corretora_criar')[0]).toMatchObject({ name: 'XP', profile: 'PF' });
  });
});
