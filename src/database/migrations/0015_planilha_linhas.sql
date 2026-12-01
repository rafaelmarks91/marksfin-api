-- MarksFin — várias linhas por categoria na planilha.
--
-- Antes: uma linha por categoria+profile, e a célula (valor do mês) era achada por
-- categoria+profile+mês — um segundo lançamento na mesma categoria sobrescrevia o primeiro.
-- Agora a célula pertence à linha: `transactions.budget_row_id`. Uma categoria pode ter N linhas
-- (ex.: Despesas Contábeis → "Contabilix" e "Certificado digital"); a descrição distingue.
--
-- Regras de imposto automático continuam por categoria, mas o valor gerado vai para uma linha
-- própria de cada linha de origem (`budget_rows.source_row_id`): duas receitas na mesma
-- categoria geram duas linhas de imposto, cada uma com seu valor por mês.
--
-- Idempotente: re-executado a cada `db:migrate`.

-- Índice simples em space_id antes de soltar o único (a FK de espaço se apoia nele).
ALTER TABLE budget_rows ADD INDEX IF NOT EXISTS budget_rows_space_profile_idx (space_id, profile);
ALTER TABLE budget_rows DROP INDEX IF EXISTS budget_rows_space_category_profile_unique;

ALTER TABLE budget_rows ADD COLUMN IF NOT EXISTS source_row_id CHAR(36) NULL AFTER recurring_until;
ALTER TABLE budget_rows ADD INDEX IF NOT EXISTS budget_rows_source_row_idx (source_row_id);

ALTER TABLE transactions ADD COLUMN IF NOT EXISTS budget_row_id CHAR(36) NULL AFTER profile;
ALTER TABLE transactions ADD INDEX IF NOT EXISTS transactions_budget_row_date_idx (budget_row_id, transaction_date);

-- Backfill (só o que ainda não tem linha). Valores sem linha nenhuma ganham uma.
INSERT INTO budget_rows (id, space_id, category_id, profile, description)
SELECT UUID(), x.space_id, x.category_id, x.profile, NULL
  FROM (
    SELECT DISTINCT t.space_id, t.category_id, t.profile
      FROM transactions t
     WHERE t.account_id IS NULL AND t.budget_row_id IS NULL AND t.category_id IS NOT NULL
       AND t.profile IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM budget_rows br
                        WHERE br.space_id = t.space_id AND br.category_id = t.category_id
                          AND br.profile = t.profile)
  ) x;

-- Até aqui havia uma linha por categoria+profile: o casamento é único.
UPDATE transactions t
  JOIN budget_rows br
    ON br.id = (SELECT b.id FROM budget_rows b
                 WHERE b.space_id = t.space_id AND b.category_id = t.category_id AND b.profile = t.profile
                 ORDER BY b.created_at LIMIT 1)
   SET t.budget_row_id = br.id
 WHERE t.account_id IS NULL AND t.budget_row_id IS NULL;

-- Linha que só tem valores gerados por regra, todos vindos de uma mesma linha de origem, vira a
-- linha derivada dela.
UPDATE budget_rows tr
   SET tr.source_row_id = (
         SELECT MIN(s.budget_row_id) FROM transactions d
           JOIN transactions s ON s.id = d.source_transaction_id
          WHERE d.budget_row_id = tr.id)
 WHERE tr.source_row_id IS NULL
   AND EXISTS (SELECT 1 FROM transactions d WHERE d.budget_row_id = tr.id AND d.source_transaction_id IS NOT NULL)
   AND NOT EXISTS (SELECT 1 FROM transactions m WHERE m.budget_row_id = tr.id AND m.source_transaction_id IS NULL)
   AND (SELECT COUNT(DISTINCT s.budget_row_id) FROM transactions d
          JOIN transactions s ON s.id = d.source_transaction_id
         WHERE d.budget_row_id = tr.id) = 1;

-- FKs depois do backfill. Apagar a linha apaga os valores dela; apagar a linha de origem apaga
-- a linha derivada (e, em cascata, os valores gerados).
SET @fk_exists = (SELECT COUNT(*) FROM information_schema.REFERENTIAL_CONSTRAINTS
                   WHERE CONSTRAINT_SCHEMA = DATABASE() AND CONSTRAINT_NAME = 'fk_transactions_budget_row');
SET @sql = IF(@fk_exists = 0,
  'ALTER TABLE transactions ADD CONSTRAINT fk_transactions_budget_row FOREIGN KEY (budget_row_id) REFERENCES budget_rows (id) ON DELETE CASCADE',
  'DO 0');
PREPARE stmt FROM @sql;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @fk_exists = (SELECT COUNT(*) FROM information_schema.REFERENTIAL_CONSTRAINTS
                   WHERE CONSTRAINT_SCHEMA = DATABASE() AND CONSTRAINT_NAME = 'fk_budget_rows_source_row');
SET @sql = IF(@fk_exists = 0,
  'ALTER TABLE budget_rows ADD CONSTRAINT fk_budget_rows_source_row FOREIGN KEY (source_row_id) REFERENCES budget_rows (id) ON DELETE CASCADE',
  'DO 0');
PREPARE stmt FROM @sql;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;
