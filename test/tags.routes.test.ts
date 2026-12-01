import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest';
import type { FastifyInstance } from 'fastify';
import { ProcedureError } from '../src/shared/errors.js';

vi.mock('../src/database/stored-procedure.executor.js', () => ({
  executePbd: vi.fn(),
  checkDatabaseReady: vi.fn(),
}));

const { executePbd } = await import('../src/database/stored-procedure.executor.js');
const { buildApp } = await import('../src/app.js');

const executePbdMock = vi.mocked(executePbd);

const SPACE_ID = '7f1c2a40-0d6e-4d43-9c1e-3f8f6a0b9b11';
const USER_ID = '0b8a7e8e-5a52-4c1c-8a3c-27a3e8f1c001';
const TAG_ID = 'c3d4e5f6-a7b8-4c9d-8e0f-1a2b3c4d5e6f';
const cookie = 'marksfin_session=token-de-teste';
const base = `/api/v1/spaces/${SPACE_ID}/tags`;

function envelope(data: unknown, meta: Record<string, unknown> = {}) {
  return { success: true, code: 'SUCCESS', message: 'ok', data, errors: [], meta, durationMs: 1 };
}

function mockPbds(handler: (input: Record<string, unknown>) => unknown) {
  executePbdMock.mockImplementation(async (input) => {
    if (input.pbd_id === 'sessao_validar') {
      return envelope({ user: { id: USER_ID, name: 'Rafael', email: 'r@example.com' } });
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

describe('tags', () => {
  it('requires a session', async () => {
    const response = await app.inject({ method: 'GET', url: base });

    expect(response.statusCode).toBe(401);
  });

  it('lists tags in camelCase with boolean flags', async () => {
    mockPbds(() =>
      envelope({
        tags: [
          {
            id: TAG_ID,
            name: 'Cartão de crédito',
            color: '#5B5FEF',
            is_archived: 0,
            rows_count: 6,
          },
        ],
      }),
    );

    const response = await app.inject({
      method: 'GET',
      url: `${base}?includeArchived=true`,
      headers: { cookie },
    });

    expect(response.statusCode).toBe(200);
    expect(response.json()).toEqual([
      {
        id: TAG_ID,
        name: 'Cartão de crédito',
        color: '#5B5FEF',
        isArchived: false,
        rowsCount: 6,
      },
    ]);
    expect(pbdCalls('tags_listar')[0]).toMatchObject({
      space_id: SPACE_ID,
      usuario_id: USER_ID,
      include_archived: true,
    });
  });

  it('creates a tag with a normalized color', async () => {
    mockPbds(() =>
      envelope({ tag: { id: TAG_ID, name: 'Viagem', color: '#FFB020' } }, { created: 1 }),
    );

    const response = await app.inject({
      method: 'POST',
      url: base,
      headers: { cookie },
      payload: { name: '  Viagem ', color: '#ffb020' },
    });

    expect(response.statusCode).toBe(201);
    expect(pbdCalls('tag_criar')[0]).toMatchObject({ name: 'Viagem', color: '#FFB020' });
  });

  it('returns 200 when an archived tag with the same name is restored', async () => {
    mockPbds(() => envelope({ tag: { id: TAG_ID } }, { created: 0 }));

    const response = await app.inject({
      method: 'POST',
      url: base,
      headers: { cookie },
      payload: { name: 'Viagem', color: '#FFB020' },
    });

    expect(response.statusCode).toBe(200);
  });

  it.each([
    ['sem nome', { name: '   ', color: '#FFB020' }],
    ['nome longo', { name: 'x'.repeat(41), color: '#FFB020' }],
    ['cor por nome', { name: 'Viagem', color: 'azul' }],
  ])('returns 400 for %s', async (_label, payload) => {
    mockPbds(() => envelope({}));

    const response = await app.inject({ method: 'POST', url: base, headers: { cookie }, payload });

    expect(response.statusCode).toBe(400);
    expect(pbdCalls('tag_criar')).toHaveLength(0);
  });

  it('maps a duplicate name to 409', async () => {
    mockPbds(() => {
      throw new ProcedureError('TAG_JA_CADASTRADA', 'Já existe uma tag com este nome.');
    });

    const response = await app.inject({
      method: 'POST',
      url: base,
      headers: { cookie },
      payload: { name: 'Cartão de crédito', color: '#5B5FEF' },
    });

    expect(response.statusCode).toBe(409);
  });

  it('updates only the fields sent', async () => {
    mockPbds(() => envelope({ tag: { id: TAG_ID, is_archived: 0 } }));

    const response = await app.inject({
      method: 'PATCH',
      url: `${base}/${TAG_ID}`,
      headers: { cookie },
      payload: { isArchived: false },
    });

    expect(response.statusCode).toBe(200);
    const [call] = pbdCalls('tag_atualizar');
    expect(call).toMatchObject({ tag_id: TAG_ID, is_archived: false });
    expect(call).not.toHaveProperty('name');
  });

  it('archives on DELETE and returns 404 for an unknown tag', async () => {
    mockPbds(() => envelope({ id: TAG_ID }));
    const archived = await app.inject({
      method: 'DELETE',
      url: `${base}/${TAG_ID}`,
      headers: { cookie },
    });
    expect(archived.statusCode).toBe(204);
    expect(pbdCalls('tag_arquivar')[0]).toMatchObject({ tag_id: TAG_ID });

    mockPbds(() => {
      throw new ProcedureError('TAG_NAO_ENCONTRADA', 'Tag não encontrada.');
    });
    const missing = await app.inject({
      method: 'DELETE',
      url: `${base}/${TAG_ID}`,
      headers: { cookie },
    });
    expect(missing.statusCode).toBe(404);
  });
});

describe('tags das linhas da planilha', () => {
  const ROW_ID = 'e1f2a3b4-c5d6-4e7f-8a9b-0c1d2e3f4a5b';

  it('lists the row → tags map with camelCase keys', async () => {
    mockPbds(() => envelope({ items: [{ row_id: ROW_ID, tag_ids: JSON.stringify([TAG_ID]) }] }));

    const response = await app.inject({
      method: 'GET',
      url: `/api/v1/spaces/${SPACE_ID}/budget-rows/tags`,
      headers: { cookie },
    });

    expect(response.statusCode).toBe(200);
    expect(response.json()).toEqual([{ rowId: ROW_ID, tagIds: [TAG_ID] }]);
    expect(pbdCalls('planilha_tags_listar')[0]).toMatchObject({
      usuario_id: USER_ID,
      space_id: SPACE_ID,
    });
  });

  it('replaces the tags of a row', async () => {
    mockPbds(() => envelope({ row_id: ROW_ID, tag_ids: [TAG_ID] }));

    const response = await app.inject({
      method: 'PUT',
      url: `/api/v1/spaces/${SPACE_ID}/budget-rows/${ROW_ID}/tags`,
      headers: { cookie },
      payload: { tagIds: [TAG_ID] },
    });

    expect(response.statusCode).toBe(200);
    expect(response.json()).toEqual({ rowId: ROW_ID, tagIds: [TAG_ID] });
    expect(pbdCalls('planilha_linha_tags_definir')[0]).toMatchObject({
      row_id: ROW_ID,
      tag_ids: [TAG_ID],
    });
  });

  it('rejects more than 10 tags before calling the procedure', async () => {
    mockPbds(() => envelope({}));
    const tagIds = Array.from(
      { length: 11 },
      (_, i) => `c3d4e5f6-a7b8-4c9d-8e0f-1a2b3c4d5e${String(i).padStart(2, '0')}`,
    );

    const response = await app.inject({
      method: 'PUT',
      url: `/api/v1/spaces/${SPACE_ID}/budget-rows/${ROW_ID}/tags`,
      headers: { cookie },
      payload: { tagIds },
    });

    expect(response.statusCode).toBe(400);
    expect(pbdCalls('planilha_linha_tags_definir')).toHaveLength(0);
  });
});
