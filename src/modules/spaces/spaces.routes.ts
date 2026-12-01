import type { FastifyInstance } from 'fastify';
import { z } from 'zod';

interface EspacosListarData {
  spaces: unknown[];
}

interface EspacoMembrosListarData {
  members: unknown[];
}

const spaceParamsSchema = z.object({ spaceId: z.string().uuid() });
const memberParamsSchema = z.object({ spaceId: z.string().uuid(), userId: z.string().uuid() });

export default async function spacesRoutes(fastify: FastifyInstance) {
  fastify.get('/spaces', { preHandler: fastify.authenticate }, async (request, reply) => {
    const envelope = await fastify.db.executePbd<EspacosListarData>(
      { pbd_id: 'espacos_listar', usuario_id: request.user!.id },
      { requestId: request.id, logger: request.log },
    );

    reply.status(200).send(envelope.data.spaces);
  });

  fastify.get(
    '/spaces/:spaceId/members',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = spaceParamsSchema.parse(request.params);

      const envelope = await fastify.db.executePbd<EspacoMembrosListarData>(
        { pbd_id: 'espaco_membros_listar', usuario_id: request.user!.id, space_id: spaceId },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data.members);
    },
  );

  fastify.delete(
    '/spaces/:spaceId/members/:userId',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId, userId } = memberParamsSchema.parse(request.params);

      await fastify.db.executePbd(
        {
          pbd_id: 'espaco_membro_remover',
          usuario_id: request.user!.id,
          space_id: spaceId,
          target_user_id: userId,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(204).send();
    },
  );
}
