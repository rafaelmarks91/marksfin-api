import fp from 'fastify-plugin';
import cookie from '@fastify/cookie';
import type { FastifyInstance, FastifyReply, FastifyRequest } from 'fastify';
import { env } from '../shared/env.js';
import { AppError } from '../shared/errors.js';
import { hashToken } from '../shared/security.js';

export const SESSION_COOKIE_NAME = 'marksfin_session';

export interface AuthenticatedUser {
  id: string;
  name: string;
  email: string;
  status: string;
  isAdmin: boolean;
}

declare module 'fastify' {
  interface FastifyRequest {
    user: AuthenticatedUser | null;
  }
  interface FastifyInstance {
    authenticate: (request: FastifyRequest, reply: FastifyReply) => Promise<void>;
    authenticateAdmin: (request: FastifyRequest, reply: FastifyReply) => Promise<void>;
    setSessionCookie: (reply: FastifyReply, token: string) => void;
    clearSessionCookie: (reply: FastifyReply) => void;
  }
}

interface SessaoValidarData {
  user: {
    id: string;
    name: string;
    email: string;
    status: string;
    is_admin: boolean | number;
  };
}

export default fp(async function authPlugin(fastify: FastifyInstance) {
  await fastify.register(cookie);

  fastify.decorateRequest('user', null);

  fastify.decorate('setSessionCookie', (reply: FastifyReply, token: string) => {
    reply.setCookie(SESSION_COOKIE_NAME, token, {
      httpOnly: true,
      secure: env.NODE_ENV === 'production',
      sameSite: 'lax',
      path: '/',
      maxAge: env.SESSION_TTL_DAYS * 24 * 60 * 60,
    });
  });

  fastify.decorate('clearSessionCookie', (reply: FastifyReply) => {
    reply.clearCookie(SESSION_COOKIE_NAME, { path: '/' });
  });

  async function validateSession(request: FastifyRequest): Promise<void> {
    const token = request.cookies[SESSION_COOKIE_NAME];

    if (!token) {
      throw new AppError('Sessao ausente.', 401, 'SESSAO_INVALIDA');
    }

    const envelope = await fastify.db.executePbd<SessaoValidarData>(
      { pbd_id: 'sessao_validar', token_hash: hashToken(token) },
      { requestId: request.id, logger: request.log },
    );

    const user = envelope.data.user;
    request.user = {
      id: user.id,
      name: user.name,
      email: user.email,
      status: user.status,
      isAdmin: user.is_admin === true || user.is_admin === 1,
    };
  }

  fastify.decorate('authenticate', async (request: FastifyRequest, _reply: FastifyReply) => {
    await validateSession(request);
  });

  fastify.decorate('authenticateAdmin', async (request: FastifyRequest, _reply: FastifyReply) => {
    await validateSession(request);

    if (!request.user!.isAdmin) {
      throw new AppError('Apenas administradores podem acessar isso.', 403, 'ACESSO_NEGADO');
    }
  });
});
