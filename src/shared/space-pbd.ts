import type { FastifyInstance, FastifyRequest } from 'fastify';
import { AppError } from './errors.js';
import { camelizeProcedureData } from './case.js';

/**
 * Chama uma PBD que opera sobre um espaço financeiro: injeta o usuário autenticado e o espaço
 * da URL (a procedure valida a associação — ADR-002), descarta parâmetros `undefined` e devolve
 * `data`/`meta` em camelCase.
 */
export async function callSpacePbd<T>(
  fastify: FastifyInstance,
  request: FastifyRequest,
  pbdId: string,
  spaceId: string,
  params: Record<string, unknown> = {},
): Promise<{ data: T; meta: Record<string, unknown> }> {
  const user = request.user;
  if (!user) throw new AppError('Sessao ausente.', 401, 'SESSAO_INVALIDA');
  const payload = Object.fromEntries(
    Object.entries(params).filter(([, value]) => value !== undefined),
  );
  const envelope = await fastify.db.executePbd(
    { pbd_id: pbdId, usuario_id: user.id, space_id: spaceId, ...payload },
    { requestId: request.id, logger: request.log },
  );
  return {
    data: camelizeProcedureData(envelope.data) as T,
    meta: camelizeProcedureData(envelope.meta) as Record<string, unknown>,
  };
}
