import type { FastifyInstance } from 'fastify';
import { z } from 'zod';

interface CategoriasListarData {
  categories: unknown[];
}

interface CategoriaCriarData {
  category: unknown;
}

interface CategoriaExcluirData {
  id: string;
  entries: number;
  derived: number;
}

const paramsSchema = z.object({ spaceId: z.string().uuid() });
const categoryParamsSchema = z.object({ spaceId: z.string().uuid(), categoryId: z.string().uuid() });

const colorSchema = z.string().regex(/^#[0-9a-fA-F]{6}$/);

// O tipo não é editável: linhas da planilha, regras e lançamentos dependem dele.
const updateCategorySchema = z
  .object({
    name: z.string().trim().min(1).max(80).optional(),
    icon: z.string().max(40).nullable().optional(),
    color: colorSchema.nullable().optional(),
  })
  .refine((body) => body.name !== undefined || body.icon !== undefined || body.color !== undefined, {
    message: 'Informe ao menos um campo para atualizar.',
  });

// `confirmar=true` é obrigatório quando a categoria já tem valores lançados.
const deleteQuerySchema = z.object({
  confirmar: z
    .enum(['true', 'false'])
    .optional()
    .transform((value) => value === 'true'),
});

const createCategorySchema = z.object({
  name: z.string().min(1).max(80),
  type: z.enum(['INCOME', 'EXPENSE', 'TRANSFER']),
  icon: z.string().max(40).optional(),
  color: colorSchema.optional(),
});

export default async function categoriesRoutes(fastify: FastifyInstance) {
  fastify.get(
    '/spaces/:spaceId/categories',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);

      const envelope = await fastify.db.executePbd<CategoriasListarData>(
        { pbd_id: 'categorias_listar', usuario_id: request.user!.id, space_id: spaceId },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data.categories);
    },
  );

  fastify.post(
    '/spaces/:spaceId/categories',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId } = paramsSchema.parse(request.params);
      const body = createCategorySchema.parse(request.body);

      const envelope = await fastify.db.executePbd<CategoriaCriarData>(
        {
          pbd_id: 'categoria_criar',
          usuario_id: request.user!.id,
          space_id: spaceId,
          name: body.name,
          type: body.type,
          icon: body.icon ?? null,
          color: body.color ?? null,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(201).send(envelope.data.category);
    },
  );

  fastify.patch(
    '/spaces/:spaceId/categories/:categoryId',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId, categoryId } = categoryParamsSchema.parse(request.params);
      const body = updateCategorySchema.parse(request.body);

      const envelope = await fastify.db.executePbd<CategoriaCriarData>(
        {
          pbd_id: 'categoria_atualizar',
          usuario_id: request.user!.id,
          space_id: spaceId,
          category_id: categoryId,
          ...(body.name !== undefined && { name: body.name }),
          ...(body.icon !== undefined && { icon: body.icon }),
          ...(body.color !== undefined && { color: body.color }),
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data.category);
    },
  );

  fastify.delete(
    '/spaces/:spaceId/categories/:categoryId',
    { preHandler: fastify.authenticate },
    async (request, reply) => {
      const { spaceId, categoryId } = categoryParamsSchema.parse(request.params);
      const { confirmar } = deleteQuerySchema.parse(request.query);

      const envelope = await fastify.db.executePbd<CategoriaExcluirData>(
        {
          pbd_id: 'categoria_excluir',
          usuario_id: request.user!.id,
          space_id: spaceId,
          category_id: categoryId,
          confirmar,
        },
        { requestId: request.id, logger: request.log },
      );

      reply.status(200).send(envelope.data);
    },
  );
}
