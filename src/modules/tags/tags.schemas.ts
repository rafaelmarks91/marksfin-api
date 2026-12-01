import { z } from 'zod';

const tagName = z
  .string()
  .trim()
  .min(1, 'Informe o nome da tag.')
  .max(40, 'Use no máximo 40 caracteres.');

const tagColor = z
  .string()
  .regex(/^#[0-9a-fA-F]{6}$/, 'Use uma cor no formato #RRGGBB.')
  .transform((value) => value.toUpperCase());

export const tagsParamsSchema = z.object({ spaceId: z.string().uuid() });

export const tagParamsSchema = tagsParamsSchema.extend({ tagId: z.string().uuid() });

export const listTagsQuerySchema = z.object({
  includeArchived: z
    .enum(['true', 'false'])
    .optional()
    .transform((value) => value === 'true'),
});

export const createTagBodySchema = z.object({ name: tagName, color: tagColor });

export const updateTagBodySchema = z
  .object({
    name: tagName.optional(),
    color: tagColor.optional(),
    isArchived: z.boolean().optional(),
  })
  .refine((body) => Object.keys(body).length > 0, {
    message: 'Informe ao menos um campo para alterar.',
  });

export const budgetRowParamsSchema = tagsParamsSchema.extend({ rowId: z.string().uuid() });

export const setRowTagsBodySchema = z.object({
  tagIds: z.array(z.string().uuid()).max(10, 'Use no máximo 10 tags por linha.'),
});
