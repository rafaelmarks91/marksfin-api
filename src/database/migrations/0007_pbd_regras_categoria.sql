-- MarksFin — regras entre categorias (lançamentos "com consequência").
--
-- Caso real: a receita da PJ gera a despesa de Imposto da própria PJ no mês seguinte, como %
-- do valor recebido. A alíquota é informada uma vez (`default_percentage`, pela regra ou pelo
-- modal do front no primeiro lançamento) e reaplicada sozinha nos meses seguintes.
--
-- Só existe o modo PERCENTAGE. A coluna `mode` ainda aceita MIRROR por histórico, mas o
-- espelhamento PJ→PF virou a categoria TRANSFER (um registro só, sem regra). Categorias
-- TRANSFER não participam de regras.
--
-- Um lançamento derivado nunca dispara outra regra (sem cascata em cadeia, sem risco de loop):
-- só a escrita "de origem" (chamada direta de planilha_valor_definir) consulta category_links.

CREATE TABLE IF NOT EXISTS category_links (
  id CHAR(36) NOT NULL PRIMARY KEY,
  space_id CHAR(36) NOT NULL,
  source_category_id CHAR(36) NOT NULL,
  source_profile ENUM('PF', 'PJ') NOT NULL,
  target_category_id CHAR(36) NOT NULL,
  target_profile ENUM('PF', 'PJ') NOT NULL,
  month_offset TINYINT NOT NULL DEFAULT 0,
  mode ENUM('MIRROR', 'PERCENTAGE') NOT NULL,
  default_percentage DECIMAL(5, 2) NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  updated_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3),
  UNIQUE KEY category_links_source_unique (space_id, source_category_id, source_profile),
  KEY category_links_target_idx (target_category_id, target_profile),
  CONSTRAINT fk_category_links_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE,
  CONSTRAINT fk_category_links_source_category FOREIGN KEY (source_category_id) REFERENCES categories (id) ON DELETE CASCADE,
  CONSTRAINT fk_category_links_target_category FOREIGN KEY (target_category_id) REFERENCES categories (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

ALTER TABLE transactions ADD COLUMN IF NOT EXISTS source_transaction_id CHAR(36) NULL AFTER transfer_group_id;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS derived_percentage DECIMAL(5, 2) NULL AFTER source_transaction_id;
ALTER TABLE transactions ADD INDEX IF NOT EXISTS transactions_source_transaction_idx (source_transaction_id);
ALTER TABLE transactions DROP FOREIGN KEY IF EXISTS fk_transactions_source_transaction;
ALTER TABLE transactions ADD CONSTRAINT fk_transactions_source_transaction
  FOREIGN KEY (source_transaction_id) REFERENCES transactions (id) ON DELETE SET NULL;

DELIMITER $$

DROP PROCEDURE IF EXISTS sp_pbd_categoria_links_listar$$

-- pbd_id: categoria_links_listar — GET /spaces/:spaceId/category-links.
CREATE PROCEDURE sp_pbd_categoria_links_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_membro CHAR(36);
  DECLARE v_links JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar regras.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));

  SELECT id INTO v_membro FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_membro IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'SPACE_ACCESS_DENIED', 'message', 'Voce nao tem acesso a este espaco.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'id', cl.id,
             'sourceCategoryId', cl.source_category_id, 'sourceProfile', cl.source_profile,
             'sourceCategoryName', sc.name, 'sourceCategoryIcon', sc.icon,
             'targetCategoryId', cl.target_category_id, 'targetProfile', cl.target_profile,
             'targetCategoryName', tc.name, 'targetCategoryIcon', tc.icon,
             'monthOffset', cl.month_offset, 'mode', cl.mode,
             'defaultPercentage', CAST(cl.default_percentage AS CHAR)
           )), JSON_ARRAY())
      INTO v_links
      FROM category_links cl
      JOIN categories sc ON sc.id = cl.source_category_id
      JOIN categories tc ON tc.id = cl.target_category_id
     WHERE cl.space_id = v_space_id
     ORDER BY cl.created_at ASC;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Regras listadas.',
      'data', JSON_OBJECT('links', JSON_EXTRACT(v_links, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_categoria_link_criar$$

-- pbd_id: categoria_link_criar — POST /spaces/:spaceId/category-links. Só OWNER. Uma regra por
-- categoria+profile de origem (não dá pra uma mesma origem alimentar dois destinos).
CREATE PROCEDURE sp_pbd_categoria_link_criar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_source_category_id CHAR(36);
  DECLARE v_source_profile VARCHAR(2);
  DECLARE v_target_category_id CHAR(36);
  DECLARE v_target_profile VARCHAR(2);
  DECLARE v_month_offset TINYINT;
  DECLARE v_default_percentage DECIMAL(5, 2);
  DECLARE v_role VARCHAR(20);
  DECLARE v_source_type VARCHAR(10);
  DECLARE v_target_type VARCHAR(10);
  DECLARE v_existing_id CHAR(36);
  DECLARE v_link_id CHAR(36);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao criar regra.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_source_category_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.source_category_id'));
  SET v_source_profile = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.source_profile'));
  SET v_target_category_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.target_category_id'));
  SET v_target_profile = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.target_profile'));
  SET v_month_offset = COALESCE(JSON_EXTRACT(p_payload, '$.month_offset'), 0);
  SET v_default_percentage = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.default_percentage')), 'null');

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode criar regras.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_source_category_id IS NULL OR v_source_profile NOT IN ('PF', 'PJ')
      OR v_target_category_id IS NULL OR v_target_profile NOT IN ('PF', 'PJ') THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe a categoria de origem e a de destino.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_source_category_id = v_target_category_id AND v_source_profile = v_target_profile THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'REGRA_INVALIDA', 'message', 'Origem e destino nao podem ser a mesma categoria e profile.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT type INTO v_source_type FROM categories WHERE id = v_source_category_id AND space_id = v_space_id LIMIT 1;
    SELECT type INTO v_target_type FROM categories WHERE id = v_target_category_id AND space_id = v_space_id LIMIT 1;

    IF v_source_type IS NULL OR v_target_type IS NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'CATEGORIA_INVALIDA', 'message', 'Categoria de origem ou destino nao encontrada neste espaco.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSEIF v_source_type = 'TRANSFER' OR v_target_type = 'TRANSFER' THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'REGRA_INVALIDA', 'message', 'Transferencias PJ->PF nao usam regras entre categorias.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      SELECT id INTO v_existing_id FROM category_links
       WHERE space_id = v_space_id AND source_category_id = v_source_category_id AND source_profile = v_source_profile
       LIMIT 1;

      IF v_existing_id IS NOT NULL THEN
        SET p_object_output = JSON_OBJECT(
          'success', FALSE, 'code', 'REGRA_DUPLICADA', 'message', 'Essa categoria de origem ja tem uma regra.',
          'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      ELSE
        SET v_link_id = UUID();

        INSERT INTO category_links (id, space_id, source_category_id, source_profile, target_category_id, target_profile, month_offset, mode, default_percentage)
          VALUES (v_link_id, v_space_id, v_source_category_id, v_source_profile, v_target_category_id, v_target_profile, v_month_offset, 'PERCENTAGE',
                  v_default_percentage);

        SET p_object_output = JSON_OBJECT(
          'success', TRUE, 'code', 'SUCCESS', 'message', 'Regra criada.',
          'data', JSON_OBJECT('link_id', v_link_id), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      END IF;
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_categoria_link_remover$$

-- pbd_id: categoria_link_remover — DELETE /spaces/:spaceId/category-links/:id. Só OWNER. Não
-- apaga lançamentos já derivados por essa regra (ficam independentes, com o vinculo antigo).
CREATE PROCEDURE sp_pbd_categoria_link_remover(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_link_id CHAR(36);
  DECLARE v_role VARCHAR(20);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao remover regra.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_link_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.link_id'));

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode remover regras.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    DELETE FROM category_links WHERE id = v_link_id AND space_id = v_space_id;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Regra removida.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_planilha_valor_definir$$

-- pbd_id: planilha_valor_definir — redefinida pra aplicar `category_links` depois de
-- salvar/limpar a célula de origem. Nunca dispara em cadeia: só essa chamada "direta" consulta
-- regras — o lançamento derivado nunca aciona outra regra.
CREATE PROCEDURE sp_pbd_planilha_valor_definir(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_row_id CHAR(36);
  DECLARE v_found_row CHAR(36);
  DECLARE v_target_row_id CHAR(36);
  DECLARE v_category_id CHAR(36);
  DECLARE v_profile VARCHAR(2);
  DECLARE v_month VARCHAR(7);
  DECLARE v_amount_raw VARCHAR(30);
  DECLARE v_amount DECIMAL(15, 2);
  DECLARE v_date DATE;
  DECLARE v_role VARCHAR(20);
  DECLARE v_category_type VARCHAR(10);
  DECLARE v_transaction_type VARCHAR(15);
  DECLARE v_row_description VARCHAR(160);
  DECLARE v_existing_id CHAR(36);
  DECLARE v_transaction_id CHAR(36);
  DECLARE v_derived_percentage_raw VARCHAR(30);
  DECLARE v_derived_percentage_provided DECIMAL(5, 2);
  -- regra de category_links aplicável a esta origem
  DECLARE v_link_id CHAR(36);
  DECLARE v_target_category_id CHAR(36);
  DECLARE v_target_profile VARCHAR(2);
  DECLARE v_month_offset TINYINT;
  DECLARE v_link_default_percentage DECIMAL(5, 2);
  DECLARE v_target_date DATE;
  DECLARE v_target_category_type VARCHAR(10);
  DECLARE v_target_amount DECIMAL(15, 2);
  DECLARE v_target_percentage DECIMAL(5, 2);
  DECLARE v_apply_cascade BOOLEAN DEFAULT FALSE;
  DECLARE v_derived_id CHAR(36);
  DECLARE v_derived_existing_percentage DECIMAL(5, 2);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao salvar celula.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_row_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.row_id'));
  SET v_month = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.month'));
  SET v_amount_raw = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.amount')), 'null');
  SET v_amount = CAST(v_amount_raw AS DECIMAL(15, 2));
  SET v_date = CONCAT(v_month, '-01');
  SET v_derived_percentage_raw = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.derived_percentage')), 'null');
  SET v_derived_percentage_provided = CAST(v_derived_percentage_raw AS DECIMAL(5, 2));

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  -- A célula pertence à linha (várias linhas por categoria — ver 0015_planilha_linhas.sql).
  SELECT br.id, br.category_id, br.profile, br.description, c.type
    INTO v_found_row, v_category_id, v_profile, v_row_description, v_category_type
    FROM budget_rows br JOIN categories c ON c.id = br.category_id
   WHERE br.id = v_row_id AND br.space_id = v_space_id LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode editar a planilha.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_found_row IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'LINHA_NAO_ENCONTRADA', 'message', 'Linha nao encontrada neste espaco.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_month IS NULL OR v_date IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe um mes valido.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
      -- Transferência PJ→PF: um único registro TRANSFER_OUT na PJ; a PF lê o mesmo registro
      -- como entrada (ver sp_pbd_resumo_mensal_obter).
      SET v_transaction_type = IF(v_category_type = 'TRANSFER', 'TRANSFER_OUT', v_category_type);

      SELECT id INTO v_existing_id FROM transactions
       WHERE budget_row_id = v_row_id AND transaction_date = v_date AND deleted_at IS NULL
       LIMIT 1;

      IF v_amount IS NULL OR v_amount = 0 THEN
        START TRANSACTION;

        IF v_existing_id IS NOT NULL THEN
          DELETE FROM transactions WHERE source_transaction_id = v_existing_id;
          DELETE FROM transactions WHERE id = v_existing_id;
        END IF;

        COMMIT;

        SET p_object_output = JSON_OBJECT(
          'success', TRUE, 'code', 'SUCCESS', 'message', 'Celula limpa.',
          'data', JSON_OBJECT('cleared', TRUE, 'rowId', v_row_id, 'categoryId', v_category_id, 'profile', v_profile, 'month', v_month),
          'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      ELSEIF v_amount < 0 THEN
        SET p_object_output = JSON_OBJECT(
          'success', FALSE, 'code', 'VALOR_INVALIDO', 'message', 'Informe um valor positivo (ou vazio para limpar a celula).',
          'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      ELSE
        START TRANSACTION;

        IF v_existing_id IS NOT NULL THEN
          -- Valor digitado deixa de ser cópia da recorrência (0013): não é mais sobrescrito.
          UPDATE transactions SET amount = v_amount, recurrence_generated = FALSE WHERE id = v_existing_id;
          SET v_transaction_id = v_existing_id;
        ELSE
          SET v_transaction_id = UUID();

          -- Despesa lançada num mês que já passou é histórico: nasce paga, pra não gerar
          -- lembrete de atraso ao preencher meses antigos. Do mês atual em diante nasce em aberto.
          INSERT INTO transactions (id, space_id, account_id, profile, budget_row_id, category_id, type, amount, description, transaction_date, paid_at, created_by)
            VALUES (v_transaction_id, v_space_id, NULL, v_profile, v_row_id, v_category_id, v_transaction_type, v_amount, COALESCE(v_row_description, ''), v_date,
                    IF(v_transaction_type = 'EXPENSE' AND v_date < DATE_FORMAT(CURDATE(), '%Y-%m-01'), CURRENT_TIMESTAMP(3), NULL),
                    v_usuario_id);
        END IF;

        -- Regra de categoria: essa origem alimenta algum destino?
        SELECT id, target_category_id, target_profile, month_offset, default_percentage
          INTO v_link_id, v_target_category_id, v_target_profile, v_month_offset, v_link_default_percentage
          FROM category_links
         WHERE space_id = v_space_id AND source_category_id = v_category_id AND source_profile = v_profile
         LIMIT 1;

        IF v_link_id IS NOT NULL THEN
          SET v_target_date = DATE_ADD(v_date, INTERVAL v_month_offset MONTH);

          SELECT id, derived_percentage INTO v_derived_id, v_derived_existing_percentage
            FROM transactions WHERE source_transaction_id = v_transaction_id LIMIT 1;

          -- Prioridade da alíquota: a informada agora > a já usada nesta célula > a da regra.
          IF v_derived_percentage_provided IS NOT NULL THEN
            SET v_target_percentage = v_derived_percentage_provided;
            UPDATE category_links SET default_percentage = v_target_percentage WHERE id = v_link_id;
          ELSEIF v_derived_existing_percentage IS NOT NULL THEN
            SET v_target_percentage = v_derived_existing_percentage;
          ELSE
            SET v_target_percentage = v_link_default_percentage;
          END IF;

          SET v_apply_cascade = v_target_percentage IS NOT NULL;

          IF v_apply_cascade THEN
            SET v_target_amount = ROUND(v_amount * v_target_percentage / 100, 2);
          END IF;

          IF v_apply_cascade THEN
            SELECT type INTO v_target_category_type FROM categories WHERE id = v_target_category_id LIMIT 1;

            -- Cada linha de origem tem a sua linha derivada no destino (mesma descrição).
            SET v_target_row_id = NULL;
            SELECT id INTO v_target_row_id FROM budget_rows
             WHERE source_row_id = v_row_id AND category_id = v_target_category_id
               AND profile = v_target_profile LIMIT 1;

            IF v_target_row_id IS NULL THEN
              SET v_target_row_id = UUID();
              INSERT INTO budget_rows (id, space_id, category_id, profile, description, source_row_id)
                VALUES (v_target_row_id, v_space_id, v_target_category_id, v_target_profile, v_row_description, v_row_id);
            END IF;

            IF v_derived_id IS NOT NULL THEN
              UPDATE transactions SET amount = v_target_amount, derived_percentage = v_target_percentage WHERE id = v_derived_id;
            ELSE
              INSERT INTO transactions (id, space_id, account_id, profile, budget_row_id, category_id, type, amount, description, transaction_date, paid_at, source_transaction_id, derived_percentage, created_by)
                VALUES (UUID(), v_space_id, NULL, v_target_profile, v_target_row_id, v_target_category_id, v_target_category_type, v_target_amount, '', v_target_date,
                        IF(v_target_category_type = 'EXPENSE' AND v_target_date < DATE_FORMAT(CURDATE(), '%Y-%m-01'), CURRENT_TIMESTAMP(3), NULL),
                        v_transaction_id, v_target_percentage, v_usuario_id);
            END IF;
          END IF;
        END IF;

        COMMIT;

        SET p_object_output = JSON_OBJECT(
          'success', TRUE, 'code', 'SUCCESS', 'message', 'Celula salva.',
          'data', JSON_OBJECT(
            'cleared', FALSE, 'transactionId', v_transaction_id, 'rowId', v_row_id, 'categoryId', v_category_id,
            'profile', v_profile, 'month', v_month, 'amount', CAST(v_amount AS CHAR)
          ),
          'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      END IF;
  END IF;
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('categoria_links_listar', 'sp_pbd_categoria_links_listar', 'Lista regras entre categorias do espaco.'),
  ('categoria_link_criar', 'sp_pbd_categoria_link_criar', 'Cria uma regra entre categorias (so OWNER).'),
  ('categoria_link_remover', 'sp_pbd_categoria_link_remover', 'Remove uma regra entre categorias (so OWNER).'),
  ('planilha_valor_definir', 'sp_pbd_planilha_valor_definir', 'Cria, atualiza ou limpa o valor de uma celula, aplicando regras de categoria (so OWNER).')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
