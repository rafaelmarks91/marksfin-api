-- MarksFin — planilha de lançamentos (tela de Lançamentos virou uma grade estilo Excel:
-- categoria x mês, edição célula a célula). Substitui a lista/filtro de lançamentos que
-- existia antes na mesma tela — decisão do produto: "deixe o registro das entradas/saídas
-- sempre nessa tabela de excel".
--
-- Um lançamento da planilha não pertence a uma conta (`account_id` fica NULL), só à
-- separação PF/PJ — `profile` é coluna direta em `transactions`.
--
-- `budget_rows` é a linha da planilha (categoria + profile + descrição livre + dia de
-- vencimento); uma categoria pode ter várias linhas, distinguidas pela descrição. Os valores por
-- mês ficam em `transactions` (account_id NULL, `budget_row_id` = a linha — ver
-- 0015_planilha_linhas.sql), uma célula = um lançamento. `transactions.paid_at` marca a despesa daquele mês como paga.
-- `budget_rows.is_recurring` + `recurring_until` (1º dia do último mês) marcam um lançamento que
-- se repete todo mês até o mês limite: o valor é replicado na hora para os meses seguintes
-- (ver 0013_pbd_recorrencia.sql).

ALTER TABLE transactions MODIFY COLUMN account_id CHAR(36) NULL;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS profile ENUM('PF', 'PJ') NULL AFTER account_id;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS paid_at DATETIME(3) NULL AFTER notes;

CREATE TABLE IF NOT EXISTS budget_rows (
  id CHAR(36) NOT NULL PRIMARY KEY,
  space_id CHAR(36) NOT NULL,
  category_id CHAR(36) NOT NULL,
  profile ENUM('PF', 'PJ') NOT NULL,
  description VARCHAR(160) NULL,
  due_day TINYINT UNSIGNED NULL,
  is_recurring BOOLEAN NOT NULL DEFAULT FALSE,
  recurring_until DATE NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  KEY budget_rows_space_profile_idx (space_id, profile),
  CONSTRAINT fk_budget_rows_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE,
  CONSTRAINT fk_budget_rows_category FOREIGN KEY (category_id) REFERENCES categories (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

ALTER TABLE budget_rows ADD COLUMN IF NOT EXISTS due_day TINYINT UNSIGNED NULL AFTER description;
ALTER TABLE budget_rows ADD COLUMN IF NOT EXISTS is_recurring BOOLEAN NOT NULL DEFAULT FALSE AFTER due_day;
ALTER TABLE budget_rows ADD COLUMN IF NOT EXISTS recurring_until DATE NULL AFTER is_recurring;
-- Modelo antigo (cópia mês a mês pelo agendador) — substituído pelo mês limite.
ALTER TABLE budget_rows DROP COLUMN IF EXISTS recurring_through;

DELIMITER $$

DROP PROCEDURE IF EXISTS sp_pbd_planilha_linhas_listar$$

-- pbd_id: planilha_linhas_listar — GET /spaces/:spaceId/budget-rows?profile=. Linhas da
-- planilha (categoria + descrição livre) de um profile (PF ou PJ).
CREATE PROCEDURE sp_pbd_planilha_linhas_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_profile VARCHAR(2);
  DECLARE v_membro CHAR(36);
  DECLARE v_rows JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar linhas da planilha.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_profile = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.profile'));

  SELECT id INTO v_membro FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_membro IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'SPACE_ACCESS_DENIED', 'message', 'Voce nao tem acesso a este espaco.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'id', br.id, 'categoryId', br.category_id, 'profile', br.profile, 'description', br.description,
             'dueDay', br.due_day, 'recurring', (br.is_recurring = TRUE),
             'recurringUntil', DATE_FORMAT(br.recurring_until, '%Y-%m'), 'sourceRowId', br.source_row_id,
             'categoryName', c.name, 'categoryType', c.type, 'categoryIcon', c.icon, 'categoryColor', c.color
           )), JSON_ARRAY())
      INTO v_rows
      FROM budget_rows br
      JOIN categories c ON c.id = br.category_id
     WHERE br.space_id = v_space_id AND br.profile = v_profile
     ORDER BY br.created_at ASC;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Linhas listadas.',
      'data', JSON_OBJECT('rows', JSON_EXTRACT(v_rows, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_planilha_linha_criar$$

-- pbd_id: planilha_linha_criar — POST /spaces/:spaceId/budget-rows. Só OWNER. Uma linha por
-- categoria+profile (não dá pra repetir a mesma categoria duas vezes no mesmo profile).
CREATE PROCEDURE sp_pbd_planilha_linha_criar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_category_id CHAR(36);
  DECLARE v_profile VARCHAR(2);
  DECLARE v_description VARCHAR(160);
  DECLARE v_is_recurring BOOLEAN;
  DECLARE v_recurring_until DATE;
  DECLARE v_role VARCHAR(20);
  DECLARE v_category_name VARCHAR(80);
  DECLARE v_category_type VARCHAR(10);
  DECLARE v_category_icon VARCHAR(40);
  DECLARE v_category_color CHAR(7);
  DECLARE v_existing_id CHAR(36);
  DECLARE v_row_id CHAR(36);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao criar linha da planilha.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_category_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.category_id'));
  SET v_profile = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.profile'));
  SET v_description = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.description')), 'null');
  SET v_is_recurring = COALESCE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.is_recurring')) = 'true', FALSE);
  SET v_recurring_until = CONCAT(NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.recurring_until')), 'null'), '-01');

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode criar linhas.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_category_id IS NULL OR v_profile NOT IN ('PF', 'PJ') THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe a categoria e o profile (PF ou PJ).',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT name, type, icon, color INTO v_category_name, v_category_type, v_category_icon, v_category_color
      FROM categories WHERE id = v_category_id AND space_id = v_space_id AND is_archived = FALSE LIMIT 1;

    IF v_category_name IS NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'CATEGORIA_INVALIDA', 'message', 'Categoria nao encontrada neste espaco.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSEIF v_category_type = 'TRANSFER' AND v_profile <> 'PJ' THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'TRANSFERENCIA_SO_PJ', 'message', 'Transferencias sao lancadas na planilha PJ e entram na PF automaticamente.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSEIF v_is_recurring AND v_recurring_until IS NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'RECORRENCIA_SEM_LIMITE', 'message', 'Informe ate que mes o lancamento se repete.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      -- Várias linhas por categoria, mas não duas com a mesma descrição.
      SELECT id INTO v_existing_id FROM budget_rows
       WHERE space_id = v_space_id AND category_id = v_category_id AND profile = v_profile
         AND source_row_id IS NULL AND description <=> v_description LIMIT 1;

      IF v_existing_id IS NOT NULL THEN
        SET p_object_output = JSON_OBJECT(
          'success', FALSE, 'code', 'LINHA_DUPLICADA', 'message', 'Essa categoria ja tem uma linha com essa descricao.',
          'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      ELSE
        SET v_row_id = UUID();

        INSERT INTO budget_rows (id, space_id, category_id, profile, description, is_recurring, recurring_until)
          VALUES (v_row_id, v_space_id, v_category_id, v_profile, v_description, v_is_recurring,
                  IF(v_is_recurring, v_recurring_until, NULL));

        SET p_object_output = JSON_OBJECT(
          'success', TRUE, 'code', 'SUCCESS', 'message', 'Linha criada.',
          'data', JSON_OBJECT('row', JSON_OBJECT(
            'id', v_row_id, 'categoryId', v_category_id, 'profile', v_profile, 'description', v_description,
            'dueDay', NULL, 'recurring', (v_is_recurring = TRUE),
            'recurringUntil', IF(v_is_recurring, DATE_FORMAT(v_recurring_until, '%Y-%m'), NULL), 'sourceRowId', NULL,
            'categoryName', v_category_name, 'categoryType', v_category_type,
            'categoryIcon', v_category_icon, 'categoryColor', v_category_color
          )),
          'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      END IF;
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_planilha_linha_atualizar$$

-- pbd_id: planilha_linha_atualizar — PATCH /spaces/:spaceId/budget-rows/:rowId. Atualização
-- parcial: só os campos presentes no payload mudam (descrição livre, dia de vencimento 1–31 e
-- recorrência com mês limite; vencimento só em despesas). Categoria e profile definem a linha.
-- Mudar a recorrência replica/recolhe os valores na hora (sp_pbd_recorrencias_gerar).
CREATE PROCEDURE sp_pbd_planilha_linha_atualizar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_row_id CHAR(36);
  DECLARE v_has_description BOOLEAN;
  DECLARE v_has_due_day BOOLEAN;
  DECLARE v_has_recurring BOOLEAN;
  DECLARE v_description VARCHAR(160);
  DECLARE v_due_day INT;
  DECLARE v_is_recurring BOOLEAN;
  DECLARE v_was_recurring BOOLEAN;
  DECLARE v_has_until BOOLEAN;
  DECLARE v_recurring_until DATE;
  DECLARE v_old_until DATE;
  DECLARE v_category_id CHAR(36);
  DECLARE v_row_profile VARCHAR(2);
  DECLARE v_duplicate_id CHAR(36);
  DECLARE v_recurrence_output JSON;
  DECLARE v_role VARCHAR(20);
  DECLARE v_existing_id CHAR(36);
  DECLARE v_category_type VARCHAR(10);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao atualizar linha.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_row_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.row_id'));
  SET v_has_description = JSON_CONTAINS_PATH(p_payload, 'one', '$.description');
  SET v_has_due_day = JSON_CONTAINS_PATH(p_payload, 'one', '$.due_day');
  SET v_description = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.description')), 'null');
  SET v_due_day = CAST(NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.due_day')), 'null') AS SIGNED);
  SET v_has_recurring = JSON_CONTAINS_PATH(p_payload, 'one', '$.is_recurring');
  SET v_is_recurring = COALESCE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.is_recurring')) = 'true', FALSE);
  SET v_has_until = JSON_CONTAINS_PATH(p_payload, 'one', '$.recurring_until');
  SET v_recurring_until = CONCAT(NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.recurring_until')), 'null'), '-01');

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode editar linhas.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_has_due_day AND v_due_day IS NOT NULL AND (v_due_day < 1 OR v_due_day > 31) THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'O dia de vencimento vai de 1 a 31.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT br.id, c.type, br.is_recurring, br.recurring_until, br.category_id, br.profile
      INTO v_existing_id, v_category_type, v_was_recurring, v_old_until, v_category_id, v_row_profile
      FROM budget_rows br JOIN categories c ON c.id = br.category_id
     WHERE br.id = v_row_id AND br.space_id = v_space_id LIMIT 1;

    IF v_existing_id IS NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'LINHA_NAO_ENCONTRADA', 'message', 'Linha nao encontrada neste espaco.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSEIF v_has_due_day AND v_due_day IS NOT NULL AND v_category_type <> 'EXPENSE' THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'VENCIMENTO_SO_DESPESA', 'message', 'So despesas tem dia de vencimento.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSEIF v_has_description AND EXISTS (
             SELECT 1 FROM budget_rows
              WHERE space_id = v_space_id AND category_id = v_category_id AND profile = v_row_profile
                AND source_row_id IS NULL AND id <> v_existing_id
                AND description <=> NULLIF(TRIM(v_description), '')) THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'LINHA_DUPLICADA', 'message', 'Essa categoria ja tem uma linha com essa descricao.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSEIF v_has_recurring AND v_is_recurring AND COALESCE(v_recurring_until, v_old_until) IS NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'RECORRENCIA_SEM_LIMITE', 'message', 'Informe ate que mes o lancamento se repete.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      UPDATE budget_rows
         SET description = IF(v_has_description, NULLIF(TRIM(v_description), ''), description),
             due_day = IF(v_has_due_day, v_due_day, due_day),
             is_recurring = IF(v_has_recurring, v_is_recurring, is_recurring),
             recurring_until = CASE
               WHEN v_has_recurring AND NOT v_is_recurring THEN NULL
               WHEN v_has_until AND v_recurring_until IS NOT NULL THEN v_recurring_until
               ELSE recurring_until END
       WHERE id = v_existing_id;

      -- Recorrência mudou (ligou, desligou ou trocou o mês limite): replica/recolhe já.
      IF v_has_recurring OR v_has_until THEN
        CALL sp_pbd_recorrencias_gerar(
          JSON_OBJECT('row_id', v_existing_id, 'usuario_id', v_usuario_id), v_recurrence_output);
      END IF;

      SELECT description, due_day, is_recurring, recurring_until
        INTO v_description, v_due_day, v_is_recurring, v_recurring_until
        FROM budget_rows WHERE id = v_existing_id;

      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Linha atualizada.',
        'data', JSON_OBJECT('row_id', v_existing_id, 'description', v_description, 'dueDay', v_due_day + 0,
                            'recurring', (v_is_recurring = TRUE),
                            'recurringUntil', DATE_FORMAT(v_recurring_until, '%Y-%m')),
        'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_planilha_valores_listar$$

-- pbd_id: planilha_valores_listar — GET /spaces/:spaceId/budget-entries?profile=&from=&to=.
-- `from`/`to` são meses (AAAA-MM); devolve um valor por categoria+mês (lançamentos com
-- account_id NULL, que só existem por causa da planilha).
CREATE PROCEDURE sp_pbd_planilha_valores_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_profile VARCHAR(2);
  DECLARE v_from_month VARCHAR(7);
  DECLARE v_to_month VARCHAR(7);
  DECLARE v_from_date DATE;
  DECLARE v_to_date DATE;
  DECLARE v_membro CHAR(36);
  DECLARE v_entries JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar valores da planilha.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_profile = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.profile'));
  SET v_from_month = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.from'));
  SET v_to_month = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.to'));
  SET v_from_date = CONCAT(v_from_month, '-01');
  SET v_to_date = LAST_DAY(CONCAT(v_to_month, '-01'));

  SELECT id INTO v_membro FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_membro IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'SPACE_ACCESS_DENIED', 'message', 'Voce nao tem acesso a este espaco.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'rowId', t.budget_row_id, 'categoryId', t.category_id, 'month', DATE_FORMAT(t.transaction_date, '%Y-%m'),
             'amount', CAST(t.amount AS CHAR), 'paid', (t.paid_at IS NOT NULL)
           )), JSON_ARRAY())
      INTO v_entries
      FROM transactions t
     WHERE t.space_id = v_space_id
       AND t.account_id IS NULL
       AND t.profile = v_profile
       AND t.deleted_at IS NULL
       AND t.transaction_date BETWEEN v_from_date AND v_to_date;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Valores listados.',
      'data', JSON_OBJECT('entries', JSON_EXTRACT(v_entries, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('planilha_linhas_listar', 'sp_pbd_planilha_linhas_listar', 'Lista linhas (categoria+descricao) da planilha de um profile.'),
  ('planilha_linha_criar', 'sp_pbd_planilha_linha_criar', 'Cria uma linha na planilha (so OWNER).'),
  ('planilha_linha_atualizar', 'sp_pbd_planilha_linha_atualizar', 'Atualiza descricao, vencimento e recorrencia de uma linha (so OWNER).'),
  ('planilha_valores_listar', 'sp_pbd_planilha_valores_listar', 'Lista os valores (celulas) de um profile num intervalo de meses.')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
