import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { env } from '../../shared/env.js';
import { generateOpaqueToken, hashToken } from '../../shared/security.js';

interface Invitation {
  id: string;
  email: string;
  role: 'OWNER' | 'VIEWER';
  status: 'PENDING' | 'ACCEPTED' | 'REVOKED' | 'EXPIRED';
  createdAt: string;
}

interface ConvitesListarData {
  invitations: Invitation[];
}

interface ConviteCriarData {
  invitation_id: string;
  email: string;
  expires_at: string;
}

const spaceParamsSchema = z.object({ spaceId: z.string().uuid() });
const invitationParamsSchema = z.object({ spaceId: z.string().uuid(), invitationId: z.string().uuid() });

const createInvitationSchema = z.object({
  email: z.string().email(),
  role: z.literal('VIEWER'),
});

export default async function invitationsRoutes(fastify: FastifyInstance) {
  fastify.get(
    '/spaces/:spaceId/invitations',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = spaceParamsSchema.parse(request.params);

      const envelope = await fastify.db.executePbd<ConvitesListarData>(
        { pbd_id: 'convites_listar', usuario_id: request.user!.id, space_id: spaceId },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data.invitations);
    },
  );

  fastify.post(
    '/spaces/:spaceId/invitations',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = spaceParamsSchema.parse(request.params);
      const body = createInvitationSchema.parse(request.body);
      const email = body.email.trim().toLowerCase();

      const token = generateOpaqueToken();
      const expiresAt = new Date(
        Date.now() + env.INVITATION_TOKEN_TTL_HOURS * 60 * 60 * 1000,
      ).toISOString();

      const envelope = await fastify.db.executePbd<ConviteCriarData>(
        {
          pbd_id: 'convite_criar',
          usuario_id: request.user!.id,
          space_id: spaceId,
          email,
          token_hash: hashToken(token),
          expires_at: expiresAt,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(201).send({
        id: envelope.data.invitation_id,
        email: envelope.data.email,
        role: 'VIEWER',
        status: 'PENDING',
      });
    },
  );

  fastify.delete(
    '/spaces/:spaceId/invitations/:invitationId',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId, invitationId } = invitationParamsSchema.parse(request.params);

      await fastify.db.executePbd(
        {
          pbd_id: 'convite_revogar',
          usuario_id: request.user!.id,
          space_id: spaceId,
          invitation_id: invitationId,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(204).send();
    },
  );
}
