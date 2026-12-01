import type { IncomingMessage } from 'node:http';
import { randomUUID } from 'node:crypto';
import Fastify from 'fastify';
import cors from '@fastify/cors';
import { env } from './shared/env.js';
import errorHandlerPlugin from './plugins/error-handler.js';
import databasePlugin from './plugins/database.js';
import authPlugin from './plugins/auth.js';
import healthRoutes from './modules/health/health.routes.js';
import authRoutes from './modules/auth/auth.routes.js';
import spacesRoutes from './modules/spaces/spaces.routes.js';
import categoriesRoutes from './modules/categories/categories.routes.js';
import budgetRoutes from './modules/budget/budget.routes.js';
import categoryLinksRoutes from './modules/categoryLinks/categoryLinks.routes.js';
import invitationsRoutes from './modules/invitations/invitations.routes.js';
import dashboardRoutes from './modules/dashboard/dashboard.routes.js';
import adminRoutes from './modules/admin/admin.routes.js';
import notificationsRoutes from './modules/notifications/notifications.routes.js';
import investmentsRoutes from './modules/investments/investments.routes.js';
import tagsRoutes from './modules/tags/tags.routes.js';

function genReqId(req: IncomingMessage): string {
  const incoming = req.headers['x-request-id'];

  if (typeof incoming === 'string' && incoming.length > 0) {
    return incoming;
  }

  if (Array.isArray(incoming) && incoming.length > 0 && incoming[0]) {
    return incoming[0];
  }

  return `req_${randomUUID()}`;
}

function resolveAppOrigin(): boolean | string | string[] {
  if (env.APP_ORIGIN === '*') {
    if (env.NODE_ENV !== 'development') {
      // Never fall back to a wildcard origin outside of development.
      return false;
    }
    return true;
  }

  const origins = env.APP_ORIGIN.split(',')
    .map((origin) => origin.trim())
    .filter((origin) => origin.length > 0);

  // Sempre lista: com uma string só, o @fastify/cors devolve o domínio configurado para
  // qualquer origem; com lista, só responde à origem que bate.
  return origins;
}

export function buildApp() {
  const fastify = Fastify({
    genReqId,
    // Em produção o Apache local repassa as requisições: confiar no X-Forwarded-* só quando
    // vem do loopback faz `request.ip`/`protocol` refletirem o cliente real.
    trustProxy: 'loopback',
    logger: {
      level: env.NODE_ENV === 'test' ? 'silent' : 'info',
    },
  });

  fastify.register(cors, {
    origin: resolveAppOrigin(),
    credentials: true,
  });

  fastify.register(errorHandlerPlugin);
  fastify.register(databasePlugin);

  fastify.register(
    async (instance) => {
      instance.register(authPlugin);
      instance.register(healthRoutes);
      instance.register(authRoutes);
      instance.register(spacesRoutes);
      instance.register(categoriesRoutes);
      instance.register(budgetRoutes);
      instance.register(categoryLinksRoutes);
      instance.register(invitationsRoutes);
      instance.register(dashboardRoutes);
      instance.register(adminRoutes);
      instance.register(notificationsRoutes);
      instance.register(investmentsRoutes);
      instance.register(tagsRoutes);
    },
    { prefix: '/api/v1' },
  );

  return fastify;
}
