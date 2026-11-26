-- MarksFin — módulo de investimentos (consolidador de carteira).
--
-- Especificação completa em marksfin-app/MODULO-INVESTIMENTOS.md e decisão de integração com a
-- B3 no ADR-007 (architecture-decisions.md). Esta migração cria só o schema; as procedures
-- (PBD) do módulo entram em migrações próprias, uma a uma, conforme forem escritas e validadas —
-- até lá o executor responde PBD_NAO_ENCONTRADO (ADR-004).
--
-- Convenções específicas do módulo:
--   * dinheiro continua DECIMAL(15,2), quantidade usa DECIMAL(24,8) e preço unitário
--     DECIMAL(20,8) — Tesouro negocia frações de 0,01 título e cotas de fundo têm 6 a 8 casas.
--   * o runner aplica todos os arquivos a cada execução, então tudo aqui é idempotente
--     (CREATE TABLE IF NOT EXISTS).
--   * `source_row_hash` é o SHA-256 calculado no backend para cada linha importada de extrato
--     da B3 (ver "Idempotência" na especificação). É o que impede duplicar uma operação quando
--     o mesmo período é importado de novo.

-- Catálogo de ativos. `space_id` NULL = ativo listado, compartilhado por todos os espaços
-- (PETR4, HGLG11, Tesouro IPCA+ 2035), com preço vindo de fonte pública. `space_id` preenchido
-- = ativo privado daquele espaço (um CDB específico, previdência), com preço manual.
-- `global_flag` existe só para garantir código único entre ativos globais: MariaDB não
-- considera NULLs iguais em índice único, então (code, global_flag) só colide quando os dois
-- são globais (global_flag = 1); ativos privados ficam com global_flag NULL e são únicos por
-- (space_id, code).
-- Ativo nunca é apagado fisicamente pelas procedures (só `is_active = FALSE`). As FKs que
-- apontam para `assets` usam CASCADE só para que excluir um espaço inteiro funcione: os ativos
-- privados do espaço e as operações que os usam somem juntos, sem depender da ordem em que o
-- InnoDB processa as cascatas.
CREATE TABLE IF NOT EXISTS assets (
  id CHAR(36) NOT NULL PRIMARY KEY,
  space_id CHAR(36) NULL,
  global_flag TINYINT NULL,
  code VARCHAR(40) NOT NULL,
  name VARCHAR(160) NOT NULL,
  asset_class ENUM('STOCK', 'FII', 'ETF', 'BDR', 'TREASURY', 'FIXED_INCOME', 'FUND', 'OTHER') NOT NULL,
  isin CHAR(12) NULL,
  cnpj CHAR(14) NULL,
  price_source ENUM('B3_COTAHIST', 'TESOURO', 'CVM', 'MANUAL') NOT NULL,
  maturity_date DATE NULL,
  indexer ENUM('PRE', 'CDI', 'SELIC', 'IPCA') NULL,
  indexer_rate DECIMAL(9, 4) NULL,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  UNIQUE KEY assets_global_code_unique (code, global_flag),
  UNIQUE KEY assets_space_code_unique (space_id, code),
  KEY assets_isin_idx (isin),
  CONSTRAINT chk_assets_scope CHECK (
    (space_id IS NULL AND global_flag = 1) OR (space_id IS NOT NULL AND global_flag IS NULL)
  ),
  CONSTRAINT fk_assets_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Preço de fechamento diário (não é cotação em tempo real — ver "Fora do MVP" na documentação
-- técnica). Gravado pelas rotinas agendadas (COTAHIST, Tesouro Transparente, CVM) ou
-- manualmente para ativos privados. Preço da época, sem ajuste por proventos.
CREATE TABLE IF NOT EXISTS asset_prices (
  asset_id CHAR(36) NOT NULL,
  price_date DATE NOT NULL,
  close_price DECIMAL(20, 8) NOT NULL,
  source ENUM('B3_COTAHIST', 'TESOURO', 'CVM', 'MANUAL') NOT NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (asset_id, price_date),
  CONSTRAINT chk_asset_prices_positive CHECK (close_price > 0),
  CONSTRAINT fk_asset_prices_asset FOREIGN KEY (asset_id) REFERENCES assets (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Séries de referência do Banco Central (SGS), para rentabilidade comparada e para marcar
-- renda fixa pós-fixada na curva. CDI e SELIC: taxa diária em %; IPCA: variação mensal em %
-- (ref_date = primeiro dia do mês).
CREATE TABLE IF NOT EXISTS benchmark_rates (
  benchmark ENUM('CDI', 'SELIC', 'IPCA') NOT NULL,
  ref_date DATE NOT NULL,
  rate_percent DECIMAL(20, 10) NOT NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (benchmark, ref_date)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Um arquivo importado (extrato da Área do Investidor da B3 ou CSV manual). O arquivo bruto
-- nunca é persistido — só o hash, para recusar o mesmo arquivo duas vezes, e os contadores.
CREATE TABLE IF NOT EXISTS investment_import_batches (
  id CHAR(36) NOT NULL PRIMARY KEY,
  space_id CHAR(36) NOT NULL,
  source ENUM('B3_NEGOCIACAO', 'B3_MOVIMENTACAO', 'B3_POSICAO', 'MANUAL_CSV') NOT NULL,
  file_name VARCHAR(255) NOT NULL,
  file_sha256 CHAR(64) NOT NULL,
  period_from DATE NULL,
  period_to DATE NULL,
  status ENUM('PROCESSED', 'PARTIAL', 'FAILED') NOT NULL,
  rows_total INT UNSIGNED NOT NULL DEFAULT 0,
  rows_imported INT UNSIGNED NOT NULL DEFAULT 0,
  rows_duplicated INT UNSIGNED NOT NULL DEFAULT 0,
  rows_ignored INT UNSIGNED NOT NULL DEFAULT 0,
  summary JSON NULL,
  created_by CHAR(36) NOT NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  UNIQUE KEY investment_import_batches_file_unique (space_id, file_sha256),
  KEY investment_import_batches_space_created_idx (space_id, created_at),
  CONSTRAINT fk_investment_import_batches_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE,
  CONSTRAINT fk_investment_import_batches_creator FOREIGN KEY (created_by) REFERENCES users (id) ON DELETE RESTRICT
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Os extratos da B3 trazem a corretora pelo nome ("XP INVESTIMENTOS CCTVM S/A"). Este mapa liga
-- esse nome à conta do tipo INVESTMENT do espaço que representa a custódia naquela corretora.
-- Preenchido pelo usuário na primeira importação que encontrar uma instituição desconhecida.
CREATE TABLE IF NOT EXISTS custody_account_links (
  id CHAR(36) NOT NULL PRIMARY KEY,
  space_id CHAR(36) NOT NULL,
  institution_name VARCHAR(160) NOT NULL,
  account_id CHAR(36) NOT NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  UNIQUE KEY custody_account_links_space_institution_unique (space_id, institution_name),
  KEY custody_account_links_account_idx (account_id),
  CONSTRAINT fk_custody_account_links_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE,
  CONSTRAINT fk_custody_account_links_account FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Operações que mudam quantidade e custo de um ativo. `account_id` é a conta INVESTMENT da
-- custódia. `gross_amount` = quantidade × preço; `fees` = corretagem + emolumentos + taxas
-- (entram no custo da compra e reduzem o valor líquido da venda). TRANSFER_IN/OUT são
-- transferências de custódia entre corretoras: mudam onde o ativo está, não o preço médio.
-- REDEMPTION/MATURITY encerram renda fixa e fundos.
CREATE TABLE IF NOT EXISTS investment_operations (
  id CHAR(36) NOT NULL PRIMARY KEY,
  space_id CHAR(36) NOT NULL,
  account_id CHAR(36) NOT NULL,
  asset_id CHAR(36) NOT NULL,
  type ENUM('BUY', 'SELL', 'SUBSCRIPTION', 'TRANSFER_IN', 'TRANSFER_OUT', 'REDEMPTION', 'MATURITY') NOT NULL,
  trade_date DATE NOT NULL,
  settlement_date DATE NULL,
  quantity DECIMAL(24, 8) NOT NULL,
  unit_price DECIMAL(20, 8) NOT NULL,
  gross_amount DECIMAL(15, 2) NOT NULL,
  fees DECIMAL(15, 2) NOT NULL DEFAULT 0,
  withholding_tax DECIMAL(15, 2) NOT NULL DEFAULT 0,
  notes VARCHAR(255) NULL,
  import_batch_id CHAR(36) NULL,
  source_row_hash CHAR(64) NULL,
  created_by CHAR(36) NOT NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  deleted_at DATETIME(3) NULL,
  UNIQUE KEY investment_operations_row_hash_unique (space_id, source_row_hash),
  KEY investment_operations_space_asset_date_idx (space_id, asset_id, trade_date),
  KEY investment_operations_account_date_idx (account_id, trade_date),
  KEY investment_operations_asset_idx (asset_id),
  KEY investment_operations_batch_idx (import_batch_id),
  CONSTRAINT chk_investment_operations_values CHECK (
    quantity > 0 AND unit_price >= 0 AND gross_amount >= 0 AND fees >= 0 AND withholding_tax >= 0
  ),
  CONSTRAINT fk_investment_operations_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE,
  CONSTRAINT fk_investment_operations_account FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE CASCADE,
  CONSTRAINT fk_investment_operations_asset FOREIGN KEY (asset_id) REFERENCES assets (id) ON DELETE CASCADE,
  CONSTRAINT fk_investment_operations_batch FOREIGN KEY (import_batch_id) REFERENCES investment_import_batches (id) ON DELETE SET NULL,
  CONSTRAINT fk_investment_operations_creator FOREIGN KEY (created_by) REFERENCES users (id) ON DELETE RESTRICT
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Eventos corporativos que mexem em quantidade ou custo sem ser compra/venda. Ficam por espaço
-- porque o extrato de Movimentação da B3 traz o efeito já calculado para o investidor (a
-- quantidade creditada no desdobro, por exemplo), não o fator do evento.
--   SPLIT / REVERSE_SPLIT: quantidade muda, custo total igual (preço médio se ajusta).
--   BONUS: quantidade aumenta e o custo total aumenta pelo custo atribuído (`cost_amount`).
--   CONVERSION: incorporação ou troca de código — quantidade e custo passam para
--               `target_asset_id`.
--   CAPITAL_RETURN: restituição de capital / amortização — reduz o custo em `cost_amount`.
-- Informe `factor` (novas por antiga) OU `quantity_delta`; se ambos vierem, vale
-- `quantity_delta`, que é o que a B3 creditou de fato.
CREATE TABLE IF NOT EXISTS corporate_events (
  id CHAR(36) NOT NULL PRIMARY KEY,
  space_id CHAR(36) NOT NULL,
  account_id CHAR(36) NOT NULL,
  asset_id CHAR(36) NOT NULL,
  type ENUM('SPLIT', 'REVERSE_SPLIT', 'BONUS', 'CONVERSION', 'CAPITAL_RETURN') NOT NULL,
  event_date DATE NOT NULL,
  factor DECIMAL(24, 12) NULL,
  quantity_delta DECIMAL(24, 8) NULL,
  cost_amount DECIMAL(15, 2) NULL,
  target_asset_id CHAR(36) NULL,
  notes VARCHAR(255) NULL,
  import_batch_id CHAR(36) NULL,
  source_row_hash CHAR(64) NULL,
  created_by CHAR(36) NOT NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  deleted_at DATETIME(3) NULL,
  UNIQUE KEY corporate_events_row_hash_unique (space_id, source_row_hash),
  KEY corporate_events_space_asset_date_idx (space_id, asset_id, event_date),
  KEY corporate_events_account_idx (account_id),
  KEY corporate_events_asset_idx (asset_id),
  KEY corporate_events_target_asset_idx (target_asset_id),
  KEY corporate_events_batch_idx (import_batch_id),
  CONSTRAINT chk_corporate_events_effect CHECK (
    factor IS NOT NULL OR quantity_delta IS NOT NULL OR type = 'CAPITAL_RETURN'
  ),
  CONSTRAINT fk_corporate_events_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE,
  CONSTRAINT fk_corporate_events_account FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE CASCADE,
  CONSTRAINT fk_corporate_events_asset FOREIGN KEY (asset_id) REFERENCES assets (id) ON DELETE CASCADE,
  CONSTRAINT fk_corporate_events_target_asset FOREIGN KEY (target_asset_id) REFERENCES assets (id) ON DELETE CASCADE,
  CONSTRAINT fk_corporate_events_batch FOREIGN KEY (import_batch_id) REFERENCES investment_import_batches (id) ON DELETE SET NULL,
  CONSTRAINT fk_corporate_events_creator FOREIGN KEY (created_by) REFERENCES users (id) ON DELETE RESTRICT
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Proventos: dividendos, JCP, rendimentos de FII e juros/cupons de renda fixa. PROVISIONED
-- vira PAID na data de pagamento. Quando o usuário optar por lançar o provento no fluxo de
-- caixa, a procedure cria uma receita (INCOME) na conta de custódia e guarda o vínculo em
-- `transaction_id` — excluir o provento exclui a receita na mesma transação.
CREATE TABLE IF NOT EXISTS investment_income (
  id CHAR(36) NOT NULL PRIMARY KEY,
  space_id CHAR(36) NOT NULL,
  account_id CHAR(36) NOT NULL,
  asset_id CHAR(36) NOT NULL,
  type ENUM('DIVIDEND', 'JCP', 'FII_INCOME', 'INTEREST', 'OTHER') NOT NULL,
  status ENUM('PROVISIONED', 'PAID') NOT NULL,
  ex_date DATE NULL,
  payment_date DATE NOT NULL,
  quantity_base DECIMAL(24, 8) NULL,
  gross_amount DECIMAL(15, 2) NOT NULL,
  withholding_tax DECIMAL(15, 2) NOT NULL DEFAULT 0,
  net_amount DECIMAL(15, 2) NOT NULL,
  transaction_id CHAR(36) NULL,
  import_batch_id CHAR(36) NULL,
  source_row_hash CHAR(64) NULL,
  created_by CHAR(36) NOT NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  deleted_at DATETIME(3) NULL,
  UNIQUE KEY investment_income_row_hash_unique (space_id, source_row_hash),
  KEY investment_income_space_payment_idx (space_id, payment_date),
  KEY investment_income_space_asset_idx (space_id, asset_id),
  KEY investment_income_account_idx (account_id),
  KEY investment_income_asset_idx (asset_id),
  KEY investment_income_transaction_idx (transaction_id),
  KEY investment_income_batch_idx (import_batch_id),
  CONSTRAINT chk_investment_income_values CHECK (
    gross_amount >= 0 AND withholding_tax >= 0 AND net_amount = gross_amount - withholding_tax
  ),
  CONSTRAINT fk_investment_income_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE,
  CONSTRAINT fk_investment_income_account FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE CASCADE,
  CONSTRAINT fk_investment_income_asset FOREIGN KEY (asset_id) REFERENCES assets (id) ON DELETE CASCADE,
  CONSTRAINT fk_investment_income_transaction FOREIGN KEY (transaction_id) REFERENCES transactions (id) ON DELETE SET NULL,
  CONSTRAINT fk_investment_income_batch FOREIGN KEY (import_batch_id) REFERENCES investment_import_batches (id) ON DELETE SET NULL,
  CONSTRAINT fk_investment_income_creator FOREIGN KEY (created_by) REFERENCES users (id) ON DELETE RESTRICT
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- Fotografia diária da carteira do espaço, calculada pela rotina noturna depois que os preços
-- do dia chegam. É a base da rentabilidade pelo método de cotas (TWR): `net_flow` é o dinheiro
-- que entrou (compras) menos o que saiu (vendas, resgates) no dia; `quota` começa em 1 e só se
-- move pela variação de preço e pelos proventos, nunca pelos aportes.
CREATE TABLE IF NOT EXISTS portfolio_daily (
  space_id CHAR(36) NOT NULL,
  ref_date DATE NOT NULL,
  market_value DECIMAL(15, 2) NOT NULL,
  cost_basis DECIMAL(15, 2) NOT NULL,
  net_flow DECIMAL(15, 2) NOT NULL,
  income_received DECIMAL(15, 2) NOT NULL DEFAULT 0,
  quota DECIMAL(20, 10) NOT NULL,
  has_stale_prices BOOLEAN NOT NULL DEFAULT FALSE,
  computed_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  PRIMARY KEY (space_id, ref_date),
  CONSTRAINT fk_portfolio_daily_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
