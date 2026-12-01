import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import { env } from '../../shared/env.js';
import { AppError } from '../../shared/errors.js';
import { generateOpaqueToken, hashIp, hashPassword, hashToken, verifyPassword } from '../../shared/security.js';
import { SESSION_COOKIE_NAME } from '../../plugins/auth.js';

interface SpaceSummary {
  id: string;
  name: string;
  currency: string;
  timezone: string;
  role: 'OWNER' | 'VIEWER';
}

interface AuthLoginData {
  user: {
    id: string;
    name: string;
    email: string;
    password_hash: string;
    status: string;
    is_admin: boolean | number;
  };
  spaces: SpaceSummary[];
}

interface AuthMeData {
  user: {
    id: string;
    name: string;
    email: string;
    status: string;
    is_admin: boolean | number;
  };
  spaces: SpaceSummary[];
}

const loginSchema = z.object({
  email: z.string().email(),
  password: z.string().min(1),
});

const changePasswordSchema = z.object({
  currentPassword: z.string().min(1),
  newPassword: z.string().min(8, 'A nova senha precisa ter pelo menos 8 caracteres.'),
});

function toBoolean(value: boolean | number): boolean {
  return value === true || value === 1;
}

export default async function authRoutes(fastify: FastifyInstance) {
  fastify.post('/auth/login', async (request, reply) => {
    const body = loginSchema.parse(request.body);
    const email = body.email.trim().toLowerCase();

    const loginEnvelope = await fastify.db.executePbd<AuthLoginData>(
      { pbd_id: 'auth_login', email },
      { requestId: request.id, logger: request.log },
    );

    const passwordMatches = await verifyPassword(loginEnvelope.data.user.password_hash, body.password);

    if (!passwordMatches) {
      throw new AppError('E-mail ou senha incorretos.', 401, 'CREDENCIAIS_INVALIDAS');
    }

    const token = generateOpaqueToken();
    const expiresAt = new Date(Date.now() + env.SESSION_TTL_DAYS * 24 * 60 * 60 * 1000).toISOString();

    await fastify.db.executePbd(
      {
        pbd_id: 'sessao_criar',
        user_id: loginEnvelope.data.user.id,
        token_hash: hashToken(token),
        expires_at: expiresAt,
        ip_hash: hashIp(request.ip),
        user_agent: request.headers['user-agent'] ?? null,
      },
      { requestId: request.id, logger: request.log },
    );

    fastify.setSessionCookie(reply, token);

    const { id, name, status, is_admin } = loginEnvelope.data.user;
    reply.status(200).send({
      user: { id, name, email, status, isAdmin: toBoolean(is_admin) },
      spaces: loginEnvelope.data.spaces,
    });
  });

  fastify.post('/auth/logout', async (request, reply) => {
    const token = request.cookies[SESSION_COOKIE_NAME];

    if (token) {
      await fastify.db.executePbd(
        { pbd_id: 'auth_logout', token_hash: hashToken(token) },
        { requestId: request.id, logger: request.log },
      );
    }

    fastify.clearSessionCookie(reply);
    reply.status(204).send();
  });

  fastify.get('/auth/me', async (request, reply) => {
    const token = request.cookies[SESSION_COOKIE_NAME];

    if (!token) {
      throw new AppError('Sessao ausente.', 401, 'SESSAO_INVALIDA');
    }

    const envelope = await fastify.db.executePbd<AuthMeData>(
      { pbd_id: 'auth_me', token_hash: hashToken(token) },
      { requestId: request.id, logger: request.log },
    );

    const { id, name, email, status, is_admin } = envelope.data.user;
    reply.status(200).send({
      user: { id, name, email, status, isAdmin: toBoolean(is_admin) },
      spaces: envelope.data.spaces,
    });
  });

  fastify.post(
    '/auth/change-password',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const body = changePasswordSchema.parse(request.body);

      const hashEnvelope = await fastify.db.executePbd<{ password_hash: string }>(
        { pbd_id: 'auth_senha_hash_obter', usuario_id: request.user!.id },
        { requestId: request.id, logger: request.log },
      );

      const currentMatches = await verifyPassword(hashEnvelope.data.password_hash, body.currentPassword);

      if (!currentMatches) {
        throw new AppError('Senha atual incorreta.', 401, 'CREDENCIAIS_INVALIDAS');
      }

      const token = request.cookies[SESSION_COOKIE_NAME];

      await fastify.db.executePbd(
        {
          pbd_id: 'auth_senha_atualizar',
          usuario_id: request.user!.id,
          password_hash: await hashPassword(body.newPassword),
          manter_token_hash: token ? hashToken(token) : null,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(204).send();
    },
  );
}
