import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { env } from '../../shared/env.js';
import { generateOpaqueToken, hashToken } from '../../shared/security.js';

interface AdminUser {
  id: string;
  name: string;
  email: string;
  status: 'ACTIVE' | 'DISABLED';
  is_admin: boolean | number;
  created_at: string;
  spaces_count: number;
}

interface AdminUsuariosListarData {
  users: AdminUser[];
}

interface SignupInvitation {
  id: string;
  email: string;
  status: 'PENDING' | 'ACCEPTED' | 'REVOKED' | 'EXPIRED';
  created_at: string;
  expires_at: string;
}

interface AdminConvitesListarData {
  invitations: SignupInvitation[];
}

interface AdminConviteCriarData {
  invitation_id: string;
  email: string;
  expires_at: string;
}

interface AdminAcessosObterData {
  totalUsers: number;
  activeUsers: number;
  adminCount: number;
  loginsToday: number;
  loginsLast7Days: number;
  dailyLogins: { date: string; count: number }[];
  recentLogins: { userId: string; name: string; email: string; createdAt: string }[];
}

const userParamsSchema = z.object({ userId: z.string().uuid() });
const invitationParamsSchema = z.object({ invitationId: z.string().uuid() });

const updateStatusSchema = z.object({
  status: z.enum(['ACTIVE', 'DISABLED']),
});

const createSignupInvitationSchema = z.object({
  email: z.string().email(),
});

const accessQuerySchema = z.object({
  days: z.coerce.number().int().min(1).max(90).optional(),
});

function toBoolean(value: boolean | number): boolean {
  return value === true || value === 1;
}

export default async function adminRoutes(fastify: FastifyInstance) {
  fastify.get('/admin/users', { preHandler: fastify.authenticateAdmin }, async (request, reply) => {
    const envelope = await fastify.db.executePbd<AdminUsuariosListarData>(
      { pbd_id: 'admin_usuarios_listar', admin_user_id: request.user!.id },
      { requestId: request.id, logger: request.log },
    );

    reply.status(200).send(
      envelope.data.users.map((user) => ({
        id: user.id,
        name: user.name,
        email: user.email,
        status: user.status,
        isAdmin: toBoolean(user.is_admin),
        createdAt: user.created_at,
        spacesCount: user.spaces_count,
      })),
    );
  });

  fastify.patch(
    '/admin/users/:userId/status',
    { preHandler: fastify.authenticateAdmin },
    async (request, reply) => {
      const { userId } = userParamsSchema.parse(request.params);
      const body = updateStatusSchema.parse(request.body);

      const envelope = await fastify.db.executePbd(
        {
          pbd_id: 'admin_usuario_status_atualizar',
          admin_user_id: request.user!.id,
          target_user_id: userId,
          status: body.status,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data);
    },
  );

  fastify.get(
    '/admin/signup-invitations',
    { preHandler: fastify.authenticateAdmin },
    async (request, reply) => {
      const envelope = await fastify.db.executePbd<AdminConvitesListarData>(
        { pbd_id: 'admin_convites_listar', admin_user_id: request.user!.id },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(
        envelope.data.invitations.map((invitation) => ({
          id: invitation.id,
          email: invitation.email,
          status: invitation.status,
          createdAt: invitation.created_at,
          expiresAt: invitation.expires_at,
        })),
      );
    },
  );

  fastify.post(
    '/admin/signup-invitations',
    { preHandler: fastify.authenticateAdmin },
    async (request, reply) => {
      const body = createSignupInvitationSchema.parse(request.body);
      const email = body.email.trim().toLowerCase();

      const token = generateOpaqueToken();
      const expiresAt = new Date(
        Date.now() + env.INVITATION_TOKEN_TTL_HOURS * 60 * 60 * 1000,
      ).toISOString();

      const envelope = await fastify.db.executePbd<AdminConviteCriarData>(
        {
          pbd_id: 'admin_convite_criar',
          admin_user_id: request.user!.id,
          email,
          token_hash: hashToken(token),
          expires_at: expiresAt,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(201).send({
        id: envelope.data.invitation_id,
        email: envelope.data.email,
        status: 'PENDING',
        expiresAt,
      });
    },
  );

  fastify.delete(
    '/admin/signup-invitations/:invitationId',
    { preHandler: fastify.authenticateAdmin },
    async (request, reply) => {
      const { invitationId } = invitationParamsSchema.parse(request.params);

      await fastify.db.executePbd(
        {
          pbd_id: 'admin_convite_revogar',
          admin_user_id: request.user!.id,
          invitation_id: invitationId,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(204).send();
    },
  );

  fastify.get('/admin/access-stats', { preHandler: fastify.authenticateAdmin }, async (request, reply) => {
    const { days } = accessQuerySchema.parse(request.query);

    const envelope = await fastify.db.executePbd<AdminAcessosObterData>(
      { pbd_id: 'admin_acessos_obter', admin_user_id: request.user!.id, dias: days ?? 14 },
      { requestId: request.id, logger: request.log },
    );

    reply.status(200).send(envelope.data);
  });
}
