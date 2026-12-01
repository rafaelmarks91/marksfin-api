import fp from 'fastify-plugin';
import type { FastifyInstance, FastifyRequest } from 'fastify';
import { AppError } from '../shared/errors.js';
import { SESSION_COOKIE_NAME, hashSessionToken, readCookie } from '../shared/session.js';

export interface AuthUser {
  id: string;
  name: string;
  email: string;
}

declare module 'fastify' {
  interface FastifyInstance {
    /** preHandler: valida a sessão no banco (`sessao_validar`) e preenche `request.authUser`. */
    authenticate: (request: FastifyRequest) => Promise<void>;
  }
  interface FastifyRequest {
    authUser?: AuthUser;
  }
}

function invalidSession(): AppError {
  return new AppError('Sessão ausente ou expirada. Entre novamente.', 401, 'SESSAO_INVALIDA');
}

/** Usuário autenticado de uma rota protegida por `fastify.authenticate`. */
export function requireAuthUser(request: FastifyRequest): AuthUser {
  if (!request.authUser) throw invalidSession();
  return request.authUser;
}

export default fp(
  async function authPlugin(fastify: FastifyInstance) {
    fastify.decorateRequest('authUser', undefined);

    fastify.decorate('authenticate', async (request: FastifyRequest) => {
      const token = readCookie(request.headers.cookie, SESSION_COOKIE_NAME);
      if (!token) throw invalidSession();

      // ADR-003: a sessão é validada no banco a cada requisição, nunca só pelo cookie.
      const envelope = await fastify.db.executePbd<{ user?: AuthUser }>(
        { pbd_id: 'sessao_validar', token_hash: hashSessionToken(token) },
        { requestId: request.id, logger: request.log },
      );

      const user = envelope.data.user;
      if (!user?.id) throw invalidSession();
      request.authUser = { id: user.id, name: user.name, email: user.email };
    });
  },
  { name: 'auth', dependencies: ['database'] },
);
