import type { FastifyInstance } from 'fastify';
import { z } from 'zod';

interface CategoryLink {
  id: string;
  sourceCategoryId: string;
  sourceProfile: 'PF' | 'PJ';
  sourceCategoryName: string;
  sourceCategoryIcon: string | null;
  targetCategoryId: string;
  targetProfile: 'PF' | 'PJ';
  targetCategoryName: string;
  targetCategoryIcon: string | null;
  monthOffset: number;
  mode: 'MIRROR' | 'PERCENTAGE';
  defaultPercentage: string | null;
}

interface CategoriaLinksListarData {
  links: CategoryLink[];
}

const paramsSchema = z.object({ spaceId: z.string().uuid() });
const linkParamsSchema = z.object({ spaceId: z.string().uuid(), linkId: z.string().uuid() });
const profileSchema = z.enum(['PF', 'PJ']);

const createLinkSchema = z.object({
  sourceCategoryId: z.string().uuid(),
  sourceProfile: profileSchema,
  targetCategoryId: z.string().uuid(),
  targetProfile: profileSchema,
  monthOffset: z.number().int().min(0).max(11).default(0),
  defaultPercentage: z
    .string()
    .regex(/^\d+(\.\d{1,2})?$/)
    .nullable()
    .optional(),
});

export default async function categoryLinksRoutes(fastify: FastifyInstance) {
  fastify.get(
    '/spaces/:spaceId/category-links',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);

      const envelope = await fastify.db.executePbd<CategoriaLinksListarData>(
        { pbd_id: 'categoria_links_listar', usuario_id: request.user!.id, space_id: spaceId },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data.links);
    },
  );

  fastify.post(
    '/spaces/:spaceId/category-links',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);
      const body = createLinkSchema.parse(request.body);

      const envelope = await fastify.db.executePbd<{ link_id: string }>(
        {
          pbd_id: 'categoria_link_criar',
          usuario_id: request.user!.id,
          space_id: spaceId,
          source_category_id: body.sourceCategoryId,
          source_profile: body.sourceProfile,
          target_category_id: body.targetCategoryId,
          target_profile: body.targetProfile,
          month_offset: body.monthOffset,
          default_percentage: body.defaultPercentage ?? null,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(201).send({ id: envelope.data.link_id });
    },
  );

  fastify.delete(
    '/spaces/:spaceId/category-links/:linkId',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId, linkId } = linkParamsSchema.parse(request.params);

      await fastify.db.executePbd(
        { pbd_id: 'categoria_link_remover', usuario_id: request.user!.id, space_id: spaceId, link_id: linkId },
        { requestId: request.id, logger: request.log },
      );

      reply.status(204).send();
    },
  );
}
