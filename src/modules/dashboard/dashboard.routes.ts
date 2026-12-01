import type { FastifyInstance } from 'fastify';
import { z } from 'zod';

interface MonthlySummaryData {
  months: unknown[];
}

interface DashboardData {
  month: string;
  expenseByCategory: { pj: unknown[]; pf: unknown[] };
}

const paramsSchema = z.object({ spaceId: z.string().uuid() });
const monthSchema = z.string().regex(/^\d{4}-\d{2}$/, 'Use o formato AAAA-MM');

const summaryQuerySchema = z.object({ from: monthSchema, to: monthSchema });
const dashboardQuerySchema = z.object({ month: monthSchema });

export default async function dashboardRoutes(fastify: FastifyInstance) {
  fastify.get(
    '/spaces/:spaceId/monthly-summary',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);
      const { from, to } = summaryQuerySchema.parse(request.query);

      const envelope = await fastify.db.executePbd<MonthlySummaryData>(
        { pbd_id: 'resumo_mensal_obter', usuario_id: request.user!.id, space_id: spaceId, from, to },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data.months);
    },
  );

  fastify.get(
    '/spaces/:spaceId/dashboard',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);
      const { month } = dashboardQuerySchema.parse(request.query);

      const envelope = await fastify.db.executePbd<DashboardData>(
        { pbd_id: 'dashboard_obter', usuario_id: request.user!.id, space_id: spaceId, month },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data);
    },
  );
}
