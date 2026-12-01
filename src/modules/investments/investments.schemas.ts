import { z } from 'zod';
import { isCalendarDate } from '../../shared/dates.js';

// Valores decimais trafegam como string (CONTRATO-API.md) e são validados no formato exato das
// colunas: quantidade DECIMAL(24,8), preço DECIMAL(20,8), dinheiro DECIMAL(15,2).

const calendarDate = z
  .string()
  .refine(isCalendarDate, { message: 'Data inválida. Use o formato AAAA-MM-DD.' });

const quantity = z
  .string()
  .regex(/^\d{1,16}(\.\d{1,8})?$/, 'Quantidade inválida.')
  .refine((value) => Number(value) > 0, { message: 'A quantidade precisa ser maior que zero.' });

const unitPrice = z.string().regex(/^\d{1,12}(\.\d{1,8})?$/, 'Preço inválido.');

const positivePrice = unitPrice.refine((value) => Number(value) > 0, {
  message: 'O preço precisa ser maior que zero.',
});

const money = z.string().regex(/^\d{1,13}(\.\d{1,2})?$/, 'Valor inválido.');

export const ASSET_CLASSES = [
  'STOCK',
  'FII',
  'ETF',
  'BDR',
  'TREASURY',
  'FIXED_INCOME',
  'FUND',
  'OTHER',
] as const;

export const OPERATION_TYPES = [
  'BUY',
  'SELL',
  'SUBSCRIPTION',
  'TRANSFER_IN',
  'TRANSFER_OUT',
  'REDEMPTION',
  'MATURITY',
] as const;

export const spaceParamsSchema = z.object({ spaceId: z.string().uuid() });

export const assetParamsSchema = spaceParamsSchema.extend({ assetId: z.string().uuid() });

export const operationParamsSchema = spaceParamsSchema.extend({ operationId: z.string().uuid() });

export const createBrokerBodySchema = z.object({
  name: z.string().trim().min(1, 'Informe o nome da corretora.').max(100),
  profile: z.enum(['PF', 'PJ']).default('PF'),
});

export const assetSearchQuerySchema = z.object({
  search: z
    .string()
    .trim()
    .max(40)
    .regex(/^[\p{L}\p{N} .+\-/]*$/u, 'Use apenas letras, números, espaço e . + - /')
    .optional(),
  limit: z.coerce.number().int().min(1).max(50).optional(),
});

export const createAssetBodySchema = z.object({
  code: z
    .string()
    .trim()
    .toUpperCase()
    .regex(/^[A-Z0-9][A-Z0-9 .+\-/]{1,39}$/, 'Código inválido.'),
  name: z.string().trim().min(2).max(160),
  assetClass: z.enum(ASSET_CLASSES),
  isin: z
    .string()
    .trim()
    .toUpperCase()
    .regex(/^[A-Z]{2}[A-Z0-9]{9}\d$/, 'ISIN inválido.')
    .optional(),
  cnpj: z
    .string()
    .regex(/^\d{14}$/, 'Informe o CNPJ só com os 14 dígitos.')
    .optional(),
  maturityDate: calendarDate.optional(),
  indexer: z.enum(['PRE', 'CDI', 'SELIC', 'IPCA']).optional(),
  indexerRate: z
    .string()
    .regex(/^\d{1,5}(\.\d{1,4})?$/, 'Taxa inválida.')
    .optional(),
});

export const manualPriceBodySchema = z.object({
  priceDate: calendarDate,
  closePrice: positivePrice,
});

export const portfolioQuerySchema = z.object({
  date: calendarDate.optional(),
});

export const positionsQuerySchema = portfolioQuerySchema.extend({
  assetClass: z.enum(ASSET_CLASSES).optional(),
});

export const operationsQuerySchema = z
  .object({
    assetId: z.string().uuid().optional(),
    accountId: z.string().uuid().optional(),
    type: z.enum(OPERATION_TYPES).optional(),
    from: calendarDate.optional(),
    to: calendarDate.optional(),
    cursor: z.string().max(200).optional(),
    limit: z.coerce.number().int().min(1).max(200).optional(),
  })
  .refine((query) => !query.from || !query.to || query.from <= query.to, {
    message: 'A data inicial precisa ser anterior à final.',
    path: ['from'],
  });

export const createOperationBodySchema = z.object({
  accountId: z.string().uuid(),
  assetId: z.string().uuid(),
  type: z.enum(OPERATION_TYPES),
  tradeDate: calendarDate,
  settlementDate: calendarDate.nullish(),
  quantity,
  unitPrice,
  fees: money.optional(),
  withholdingTax: money.optional(),
  notes: z.string().trim().max(255).nullish(),
});

export const updateOperationBodySchema = z
  .object({
    accountId: z.string().uuid().optional(),
    type: z.enum(OPERATION_TYPES).optional(),
    tradeDate: calendarDate.optional(),
    settlementDate: calendarDate.nullable().optional(),
    quantity: quantity.optional(),
    unitPrice: unitPrice.optional(),
    fees: money.optional(),
    withholdingTax: money.optional(),
    notes: z.string().trim().max(255).nullable().optional(),
  })
  .refine((body) => Object.keys(body).length > 0, {
    message: 'Informe ao menos um campo para alterar.',
  });

export type CreateOperationBody = z.infer<typeof createOperationBodySchema>;
export type UpdateOperationBody = z.infer<typeof updateOperationBodySchema>;
