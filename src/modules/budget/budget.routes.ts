import type { FastifyInstance } from 'fastify';
import { z } from 'zod';

interface BudgetRow {
  id: string;
  categoryId: string;
  profile: 'PF' | 'PJ';
  description: string | null;
  dueDay: number | null;
  recurring: boolean;
  /** Último mês da recorrência (AAAA-MM); null se não recorrente. */
  recurringUntil: string | null;
  categoryName: string;
  categoryType: 'INCOME' | 'EXPENSE' | 'TRANSFER';
  categoryIcon: string | null;
  categoryColor: string | null;
}

interface PlanilhaLinhasListarData {
  rows: BudgetRow[];
}

interface PlanilhaLinhaCriarData {
  row: BudgetRow;
}

interface BudgetEntry {
  rowId: string;
  categoryId: string;
  month: string;
  amount: string;
  paid: boolean;
}

interface PlanilhaValoresListarData {
  entries: BudgetEntry[];
}

interface PlanilhaValorDefinirData {
  cleared: boolean;
  transactionId?: string;
  categoryId: string;
  profile: 'PF' | 'PJ';
  month: string;
  amount?: string;
}

const paramsSchema = z.object({ spaceId: z.string().uuid() });
const rowParamsSchema = z.object({ spaceId: z.string().uuid(), rowId: z.string().uuid() });
const profileSchema = z.enum(['PF', 'PJ']);
const monthSchema = z.string().regex(/^\d{4}-\d{2}$/, 'Use o formato AAAA-MM');

const listRowsQuerySchema = z.object({ profile: profileSchema });

const createRowSchema = z.object({
  categoryId: z.string().uuid(),
  profile: profileSchema,
  description: z.string().max(160).nullable().optional(),
  recurring: z.boolean().optional(),
  recurringUntil: monthSchema.optional(),
});

const updateRowSchema = z
  .object({
    description: z.string().max(160).nullable().optional(),
    dueDay: z.number().int().min(1).max(31).nullable().optional(),
    recurring: z.boolean().optional(),
    recurringUntil: monthSchema.optional(),
  })
  .refine(
    (body) =>
      body.description !== undefined ||
      body.dueDay !== undefined ||
      body.recurring !== undefined ||
      body.recurringUntil !== undefined,
    { message: 'Informe description, dueDay, recurring e/ou recurringUntil' },
  );

const deleteRowQuerySchema = z.object({
  confirmar: z
    .enum(['true', 'false'])
    .optional()
    .transform((value) => value === 'true'),
});

// A célula é identificada pela linha (uma categoria pode ter várias linhas) + mês.
const setPaymentSchema = z.object({
  rowId: z.string().uuid(),
  month: monthSchema,
  paid: z.boolean(),
});

const listEntriesQuerySchema = z.object({
  profile: profileSchema,
  from: monthSchema,
  to: monthSchema,
});

const amountSchema = z
  .string()
  .regex(/^\d+(\.\d{1,2})?$/, 'Use um valor decimal positivo, ex.: 89.90');
const percentageSchema = z
  .string()
  .regex(/^\d+(\.\d{1,2})?$/, 'Use uma porcentagem decimal, ex.: 15.5');

// Novo lançamento pelo formulário: linha (criada se faltar) + valor do mês + recorrência.
const createEntrySchema = z
  .object({
    categoryId: z.string().uuid(),
    profile: profileSchema,
    description: z.string().max(160).nullable().optional(),
    month: monthSchema,
    amount: amountSchema,
    derivedPercentage: percentageSchema.nullable().optional(),
    recurring: z.boolean().optional(),
    recurringUntil: monthSchema.optional(),
    /** Dia de vencimento (só despesas) — usado nos lembretes de pagamento. */
    dueDay: z.number().int().min(1).max(31).nullable().optional(),
  })
  .refine((body) => !body.recurring || (body.recurringUntil && body.recurringUntil > body.month), {
    message: 'Informe um mês limite depois do mês do lançamento.',
    path: ['recurringUntil'],
  });

const setEntrySchema = z.object({
  rowId: z.string().uuid(),
  month: monthSchema,
  amount: amountSchema.nullable().optional(),
  derivedPercentage: percentageSchema.nullable().optional(),
});

export default async function budgetRoutes(fastify: FastifyInstance) {
  fastify.get(
    '/spaces/:spaceId/budget-rows',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);
      const { profile } = listRowsQuerySchema.parse(request.query);

      const envelope = await fastify.db.executePbd<PlanilhaLinhasListarData>(
        {
          pbd_id: 'planilha_linhas_listar',
          usuario_id: request.user!.id,
          space_id: spaceId,
          profile,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data.rows);
    },
  );

  fastify.post(
    '/spaces/:spaceId/budget-rows',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);
      const body = createRowSchema.parse(request.body);

      const envelope = await fastify.db.executePbd<PlanilhaLinhaCriarData>(
        {
          pbd_id: 'planilha_linha_criar',
          usuario_id: request.user!.id,
          space_id: spaceId,
          category_id: body.categoryId,
          profile: body.profile,
          description: body.description ?? null,
          is_recurring: body.recurring ?? false,
          recurring_until: body.recurringUntil ?? null,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(201).send(envelope.data.row);
    },
  );

  fastify.patch(
    '/spaces/:spaceId/budget-rows/:rowId',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId, rowId } = rowParamsSchema.parse(request.params);
      const body = updateRowSchema.parse(request.body);

      const envelope = await fastify.db.executePbd(
        {
          pbd_id: 'planilha_linha_atualizar',
          usuario_id: request.user!.id,
          space_id: spaceId,
          row_id: rowId,
          // Atualização parcial: a procedure só mexe nos campos presentes no payload.
          ...(body.description !== undefined && { description: body.description }),
          ...(body.dueDay !== undefined && { due_day: body.dueDay }),
          ...(body.recurring !== undefined && { is_recurring: body.recurring }),
          ...(body.recurringUntil !== undefined && { recurring_until: body.recurringUntil }),
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data);
    },
  );

  fastify.delete(
    '/spaces/:spaceId/budget-rows/:rowId',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId, rowId } = rowParamsSchema.parse(request.params);
      // `confirmar=true` é obrigatório quando a linha já tem valores lançados.
      const { confirmar } = deleteRowQuerySchema.parse(request.query);

      const envelope = await fastify.db.executePbd(
        {
          pbd_id: 'planilha_linha_excluir',
          usuario_id: request.user!.id,
          space_id: spaceId,
          row_id: rowId,
          confirmar,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data);
    },
  );

  fastify.get(
    '/spaces/:spaceId/budget-entries',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);
      const { profile, from, to } = listEntriesQuerySchema.parse(request.query);

      const envelope = await fastify.db.executePbd<PlanilhaValoresListarData>(
        {
          pbd_id: 'planilha_valores_listar',
          usuario_id: request.user!.id,
          space_id: spaceId,
          profile,
          from,
          to,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data.entries);
    },
  );

  fastify.post(
    '/spaces/:spaceId/budget-entries',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);
      const body = createEntrySchema.parse(request.body);

      const envelope = await fastify.db.executePbd(
        {
          pbd_id: 'planilha_lancamento_criar',
          usuario_id: request.user!.id,
          space_id: spaceId,
          category_id: body.categoryId,
          profile: body.profile,
          description: body.description ?? null,
          month: body.month,
          amount: body.amount,
          derived_percentage: body.derivedPercentage ?? null,
          is_recurring: body.recurring ?? false,
          recurring_until: body.recurring ? body.recurringUntil : null,
          due_day: body.dueDay ?? null,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(201).send(envelope.data);
    },
  );

  fastify.put(
    '/spaces/:spaceId/budget-entries',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);
      const body = setEntrySchema.parse(request.body);

      const envelope = await fastify.db.executePbd<PlanilhaValorDefinirData>(
        {
          pbd_id: 'planilha_valor_definir',
          usuario_id: request.user!.id,
          space_id: spaceId,
          row_id: body.rowId,
          month: body.month,
          amount: body.amount ?? null,
          derived_percentage: body.derivedPercentage ?? null,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data);
    },
  );

  fastify.put(
    '/spaces/:spaceId/budget-entries/payment',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);
      const body = setPaymentSchema.parse(request.body);

      const envelope = await fastify.db.executePbd(
        {
          pbd_id: 'planilha_pagamento_definir',
          usuario_id: request.user!.id,
          space_id: spaceId,
          row_id: body.rowId,
          month: body.month,
          paid: body.paid,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data);
    },
  );
}
