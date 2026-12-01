import type { FastifyInstance } from 'fastify';
import { callSpacePbd } from '../../shared/space-pbd.js';
import {
  budgetRowParamsSchema,
  createTagBodySchema,
  listTagsQuerySchema,
  setRowTagsBodySchema,
  tagParamsSchema,
  tagsParamsSchema,
  updateTagBodySchema,
} from './tags.schemas.js';

/**
 * Tags das linhas da planilha (agrupamentos livres como "Cartão de crédito"). Leitura para
 * membro, escrita só para OWNER — a procedure decide. DELETE arquiva (os vínculos ficam).
 */
export default async function tagsRoutes(fastify: FastifyInstance) {
  fastify.addHook('preHandler', fastify.authenticate);

  fastify.get('/spaces/:spaceId/tags', async (request) => {
    const { spaceId } = tagsParamsSchema.parse(request.params);
    const query = listTagsQuerySchema.parse(request.query);
    const { data } = await callSpacePbd<{ tags: unknown[] }>(
      fastify,
      request,
      'tags_listar',
      spaceId,
      {
        include_archived: query.includeArchived,
      },
    );
    return data.tags;
  });

  fastify.post('/spaces/:spaceId/tags', async (request, reply) => {
    const { spaceId } = tagsParamsSchema.parse(request.params);
    const body = createTagBodySchema.parse(request.body);
    const { data, meta } = await callSpacePbd<{ tag: unknown }>(
      fastify,
      request,
      'tag_criar',
      spaceId,
      {
        name: body.name,
        color: body.color,
      },
    );
    // Nome de uma tag arquivada: a procedure reativa a existente em vez de criar outra.
    reply.status(meta.created === true ? 201 : 200);
    return data.tag;
  });

  fastify.patch('/spaces/:spaceId/tags/:tagId', async (request) => {
    const { spaceId, tagId } = tagParamsSchema.parse(request.params);
    const body = updateTagBodySchema.parse(request.body);
    const { data } = await callSpacePbd<{ tag: unknown }>(
      fastify,
      request,
      'tag_atualizar',
      spaceId,
      {
        tag_id: tagId,
        name: body.name,
        color: body.color,
        is_archived: body.isArchived,
      },
    );
    return data.tag;
  });

  fastify.delete('/spaces/:spaceId/tags/:tagId', async (request, reply) => {
    const { spaceId, tagId } = tagParamsSchema.parse(request.params);
    await callSpacePbd(fastify, request, 'tag_arquivar', spaceId, { tag_id: tagId });
    reply.status(204).send();
  });

  // ---- Tags das linhas da planilha ----------------------------------------------------------

  fastify.get('/spaces/:spaceId/budget-rows/tags', async (request) => {
    const { spaceId } = tagsParamsSchema.parse(request.params);
    const { data } = await callSpacePbd<{ items: unknown[] }>(
      fastify,
      request,
      'planilha_tags_listar',
      spaceId,
    );
    return data.items;
  });

  fastify.put('/spaces/:spaceId/budget-rows/:rowId/tags', async (request) => {
    const { spaceId, rowId } = budgetRowParamsSchema.parse(request.params);
    const body = setRowTagsBodySchema.parse(request.body);
    const { data } = await callSpacePbd(fastify, request, 'planilha_linha_tags_definir', spaceId, {
      row_id: rowId,
      tag_ids: body.tagIds,
    });
    return data;
  });
}
