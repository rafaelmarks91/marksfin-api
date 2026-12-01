import type { FastifyInstance, FastifyRequest } from 'fastify';
import { callSpacePbd } from '../../shared/space-pbd.js';
import { todayInTimeZone } from '../../shared/dates.js';
import {
  assetParamsSchema,
  assetSearchQuerySchema,
  createAssetBodySchema,
  createBrokerBodySchema,
  createOperationBodySchema,
  manualPriceBodySchema,
  operationParamsSchema,
  operationsQuerySchema,
  portfolioQuerySchema,
  positionsQuerySchema,
  spaceParamsSchema,
  updateOperationBodySchema,
} from './investments.schemas.js';
import { decodeOperationsCursor, encodeOperationsCursor } from './operations-cursor.js';

/**
 * Módulo de investimentos, fase 1 (MODULO-INVESTIMENTOS.md §8). As rotas só validam a forma da
 * entrada e chamam a PBD: papel no espaço, preço médio e posição são decididos nas procedures
 * (ADR-001/ADR-002). Leitura para membro, escrita só para OWNER — a procedure recusa.
 */
export default async function investmentsRoutes(fastify: FastifyInstance) {
  fastify.addHook('preHandler', fastify.authenticate);

  const callPbd = <T>(
    request: FastifyRequest,
    pbdId: string,
    spaceId: string,
    params: Record<string, unknown> = {},
  ) => callSpacePbd<T>(fastify, request, pbdId, spaceId, params);

  // ---- Corretoras (contas INVESTMENT) ------------------------------------------------------

  fastify.get('/spaces/:spaceId/portfolio/brokers', async (request) => {
    const { spaceId } = spaceParamsSchema.parse(request.params);
    const { data } = await callPbd<{ items: unknown[] }>(request, 'corretoras_listar', spaceId);
    return data.items;
  });

  fastify.post('/spaces/:spaceId/portfolio/brokers', async (request, reply) => {
    const { spaceId } = spaceParamsSchema.parse(request.params);
    const body = createBrokerBodySchema.parse(request.body);
    const { data } = await callPbd<{ broker: unknown }>(request, 'corretora_criar', spaceId, {
      name: body.name,
      profile: body.profile,
    });
    reply.status(201);
    return data.broker;
  });

  // ---- Catálogo de ativos -------------------------------------------------------------------

  fastify.get('/spaces/:spaceId/assets', async (request) => {
    const { spaceId } = spaceParamsSchema.parse(request.params);
    const query = assetSearchQuerySchema.parse(request.query);
    const { data } = await callPbd<{ assets: unknown[] }>(request, 'ativos_buscar', spaceId, {
      search: query.search || undefined,
      limit: query.limit,
    });
    return data.assets;
  });

  fastify.post('/spaces/:spaceId/assets', async (request, reply) => {
    const { spaceId } = spaceParamsSchema.parse(request.params);
    const body = createAssetBodySchema.parse(request.body);
    const { data, meta } = await callPbd<{ asset: unknown }>(request, 'ativo_cadastrar', spaceId, {
      code: body.code,
      name: body.name,
      asset_class: body.assetClass,
      isin: body.isin,
      cnpj: body.cnpj,
      maturity_date: body.maturityDate,
      indexer: body.indexer,
      indexer_rate: body.indexerRate,
    });
    // Ativo global que já existia no catálogo: devolve o existente com 200, não 201.
    reply.status(meta.created === true ? 201 : 200);
    return data.asset;
  });

  fastify.post('/spaces/:spaceId/assets/:assetId/prices', async (request, reply) => {
    const { spaceId, assetId } = assetParamsSchema.parse(request.params);
    const body = manualPriceBodySchema.parse(request.body);
    const { data } = await callPbd(request, 'ativo_preco_manual', spaceId, {
      asset_id: assetId,
      price_date: body.priceDate,
      close_price: body.closePrice,
    });
    reply.status(201);
    return data;
  });

  // ---- Carteira -----------------------------------------------------------------------------

  fastify.get('/spaces/:spaceId/portfolio', async (request) => {
    const { spaceId } = spaceParamsSchema.parse(request.params);
    const query = portfolioQuerySchema.parse(request.query);
    const { data } = await callPbd(request, 'carteira_resumo', spaceId, {
      date: query.date ?? todayInTimeZone(),
    });
    return data;
  });

  fastify.get('/spaces/:spaceId/portfolio/positions', async (request) => {
    const { spaceId } = spaceParamsSchema.parse(request.params);
    const query = positionsQuerySchema.parse(request.query);
    const { data } = await callPbd(request, 'carteira_posicoes', spaceId, {
      date: query.date ?? todayInTimeZone(),
      asset_class: query.assetClass,
    });
    return data;
  });

  // ---- Operações ----------------------------------------------------------------------------

  fastify.get('/spaces/:spaceId/portfolio/operations', async (request) => {
    const { spaceId } = spaceParamsSchema.parse(request.params);
    const query = operationsQuerySchema.parse(request.query);
    const cursor = query.cursor ? decodeOperationsCursor(query.cursor) : undefined;

    const { data } = await callPbd<{
      items: unknown[];
      nextCursor: { date: string; id: string } | null;
    }>(request, 'operacoes_listar', spaceId, {
      asset_id: query.assetId,
      account_id: query.accountId,
      type: query.type,
      date_from: query.from,
      date_to: query.to,
      cursor_date: cursor?.date,
      cursor_id: cursor?.id,
      limit: query.limit,
    });

    return {
      items: data.items,
      nextCursor: data.nextCursor ? encodeOperationsCursor(data.nextCursor) : null,
    };
  });

  fastify.post('/spaces/:spaceId/portfolio/operations', async (request, reply) => {
    const { spaceId } = spaceParamsSchema.parse(request.params);
    const body = createOperationBodySchema.parse(request.body);
    const { data } = await callPbd<{ operation: unknown }>(request, 'operacao_criar', spaceId, {
      account_id: body.accountId,
      asset_id: body.assetId,
      type: body.type,
      trade_date: body.tradeDate,
      settlement_date: body.settlementDate ?? undefined,
      quantity: body.quantity,
      unit_price: body.unitPrice,
      fees: body.fees,
      withholding_tax: body.withholdingTax,
      notes: body.notes ?? undefined,
    });
    reply.status(201);
    return data.operation;
  });

  fastify.patch('/spaces/:spaceId/portfolio/operations/:operationId', async (request) => {
    const { spaceId, operationId } = operationParamsSchema.parse(request.params);
    const body = updateOperationBodySchema.parse(request.body);
    const { data } = await callPbd<{ operation: unknown }>(request, 'operacao_atualizar', spaceId, {
      operation_id: operationId,
      account_id: body.accountId,
      type: body.type,
      trade_date: body.tradeDate,
      // A procedure entende "" como "limpar o campo" e ausência como "manter".
      settlement_date: body.settlementDate === null ? '' : body.settlementDate,
      quantity: body.quantity,
      unit_price: body.unitPrice,
      fees: body.fees,
      withholding_tax: body.withholdingTax,
      notes: body.notes === null ? '' : body.notes,
    });
    return data.operation;
  });

  fastify.delete('/spaces/:spaceId/portfolio/operations/:operationId', async (request, reply) => {
    const { spaceId, operationId } = operationParamsSchema.parse(request.params);
    await callPbd(request, 'operacao_excluir', spaceId, { operation_id: operationId });
    reply.status(204).send();
  });
}
