import type { FastifyInstance } from 'fastify';
import { z } from 'zod';

interface NotificacoesListarData {
  items: unknown[];
  unreadCount: number;
}

const notificationParamsSchema = z.object({ notificationId: z.string().uuid() });

export default async function notificationsRoutes(fastify: FastifyInstance) {
  fastify.get('/notifications', { preHandler: fastify.authenticate }, async (request, reply) => {
    const envelope = await fastify.db.executePbd<NotificacoesListarData>(
      { pbd_id: 'notificacoes_listar', usuario_id: request.user!.id },
      { requestId: request.id, logger: request.log },
    );

    reply.status(200).send(envelope.data);
  });

  fastify.post(
    '/notifications/:notificationId/read',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { notificationId } = notificationParamsSchema.parse(request.params);

      await fastify.db.executePbd(
        { pbd_id: 'notificacoes_marcar_lidas', usuario_id: request.user!.id, notification_id: notificationId },
        { requestId: request.id, logger: request.log },
      );

      reply.status(204).send();
    },
  );

  fastify.post('/notifications/read-all', { preHandler: fastify.authenticate }, async (request, reply) => {
    await fastify.db.executePbd(
      { pbd_id: 'notificacoes_marcar_lidas', usuario_id: request.user!.id },
      { requestId: request.id, logger: request.log },
    );

    reply.status(204).send();
  });
}
