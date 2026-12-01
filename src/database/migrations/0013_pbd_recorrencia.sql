-- MarksFin — lançamentos recorrentes com mês limite.
--
-- Uma linha recorrente (`budget_rows.is_recurring` + `recurring_until`, 1º dia do último mês)
-- repete o mesmo valor todo mês até o mês limite. A replicação acontece na hora — ao criar o
-- lançamento ou ao mudar a recorrência da linha —, não por agendador: os meses futuros já
-- aparecem preenchidos na planilha.
--
-- Cada cópia passa por `sp_pbd_planilha_valor_definir`, então nasce como um valor digitado:
-- despesa em aberto (gera lembrete de vencimento) e regras de imposto automático aplicadas.
-- `transactions.recurrence_generated` marca as cópias: só elas são sobrescritas ou recolhidas
-- quando a recorrência muda. Valor digitado pelo usuário (ou despesa já paga) nunca é tocado.

ALTER TABLE transactions ADD COLUMN IF NOT EXISTS recurrence_generated BOOLEAN NOT NULL DEFAULT FALSE AFTER derived_percentage;

-- Linhas do modelo antigo (recorrência sem fim) ficam não recorrentes até ganharem um limite.
UPDATE budget_rows SET is_recurring = FALSE WHERE is_recurring = TRUE AND recurring_until IS NULL;

DELIMITER $$

DROP PROCEDURE IF EXISTS sp_pbd_recorrencias_gerar$$

-- pbd_id: recorrencias_gerar — interno (chamado por sp_pbd_planilha_lancamento_criar e
-- sp_pbd_planilha_linha_atualizar). Payload: `row_id`, `usuario_id` (OWNER, já validado por
-- quem chama) e, opcional, `from_month` (AAAA-MM) — o mês cujo valor é replicado; sem ele, vale
-- o último valor digitado até o mês limite.
--   * Linha recorrente: replica o valor-base nos meses seguintes até o limite (células vazias ou
--     cópias em aberto) e recolhe as cópias em aberto depois do limite (limite encurtado).
--   * Linha não recorrente: recolhe as cópias em aberto depois do mês atual.
CREATE PROCEDURE sp_pbd_recorrencias_gerar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_row_id CHAR(36);
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_from_month VARCHAR(7);
  DECLARE v_found CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_category_id CHAR(36);
  DECLARE v_profile VARCHAR(2);
  DECLARE v_is_recurring BOOLEAN;
  DECLARE v_until DATE;
  DECLARE v_base_date DATE;
  DECLARE v_base_amount DECIMAL(15, 2);
  DECLARE v_cleanup_after DATE;
  DECLARE v_months JSON;
  DECLARE v_count INT DEFAULT 0;
  DECLARE v_i INT DEFAULT 0;
  DECLARE v_date DATE;
  DECLARE v_cell_id CHAR(36);
  DECLARE v_cell_generated BOOLEAN;
  DECLARE v_cell_paid DATETIME(3);
  DECLARE v_cell_output JSON;
  DECLARE v_created INT DEFAULT 0;
  DECLARE v_removed INT DEFAULT 0;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao replicar lancamento recorrente.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_row_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.row_id'));
  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_from_month = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.from_month')), 'null');

  SELECT id, space_id, category_id, profile, is_recurring, recurring_until
    INTO v_found, v_space_id, v_category_id, v_profile, v_is_recurring, v_until
    FROM budget_rows WHERE id = v_row_id LIMIT 1;

  IF v_found IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'LINHA_NAO_ENCONTRADA', 'message', 'Linha nao encontrada.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    IF v_is_recurring AND v_until IS NOT NULL THEN
      SET v_cleanup_after = v_until;
    ELSE
      SET v_cleanup_after = DATE_FORMAT(CURDATE(), '%Y-%m-01');
    END IF;

    -- 1) Recolhe cópias em aberto que ficaram fora do período. Lista fechada antes do laço
    --    (chamar outra procedure dentro de um cursor encerraria o laço cedo).
    SELECT COALESCE(JSON_ARRAYAGG(DATE_FORMAT(transaction_date, '%Y-%m')), JSON_ARRAY()) INTO v_months
      FROM transactions
     WHERE budget_row_id = v_row_id AND deleted_at IS NULL AND recurrence_generated = TRUE
       AND paid_at IS NULL AND transaction_date > v_cleanup_after;

    SET v_count = JSON_LENGTH(v_months);
    SET v_i = 0;
    WHILE v_i < v_count DO
      CALL sp_pbd_planilha_valor_definir(JSON_OBJECT(
        'usuario_id', v_usuario_id, 'space_id', v_space_id, 'row_id', v_row_id,
        'month', JSON_UNQUOTE(JSON_EXTRACT(v_months, CONCAT('$[', v_i, ']'))), 'amount', NULL
      ), v_cell_output);
      SET v_removed = v_removed + 1;
      SET v_i = v_i + 1;
    END WHILE;

    -- 2) Replica o valor-base até o mês limite.
    IF v_is_recurring AND v_until IS NOT NULL THEN
      IF v_from_month IS NOT NULL THEN
        SELECT transaction_date, amount INTO v_base_date, v_base_amount FROM transactions
         WHERE budget_row_id = v_row_id AND deleted_at IS NULL AND transaction_date = CONCAT(v_from_month, '-01')
         LIMIT 1;
      ELSE
        SELECT transaction_date, amount INTO v_base_date, v_base_amount FROM transactions
         WHERE budget_row_id = v_row_id AND deleted_at IS NULL AND recurrence_generated = FALSE
           AND transaction_date <= v_until
         ORDER BY transaction_date DESC
         LIMIT 1;
      END IF;

      IF v_base_date IS NOT NULL THEN
        SET v_date = DATE_ADD(v_base_date, INTERVAL 1 MONTH);

        WHILE v_date <= v_until DO
          SET v_cell_id = NULL;
          SET v_cell_generated = NULL;
          SET v_cell_paid = NULL;

          SELECT id, recurrence_generated, paid_at INTO v_cell_id, v_cell_generated, v_cell_paid
            FROM transactions
           WHERE budget_row_id = v_row_id AND deleted_at IS NULL AND transaction_date = v_date
           LIMIT 1;

          -- Só célula vazia ou cópia ainda em aberto; valor digitado ou já pago fica.
          IF v_cell_id IS NULL OR (v_cell_generated AND v_cell_paid IS NULL) THEN
            CALL sp_pbd_planilha_valor_definir(JSON_OBJECT(
              'usuario_id', v_usuario_id, 'space_id', v_space_id, 'row_id', v_row_id,
              'month', DATE_FORMAT(v_date, '%Y-%m'), 'amount', CAST(v_base_amount AS CHAR)
            ), v_cell_output);

            IF JSON_UNQUOTE(JSON_EXTRACT(v_cell_output, '$.success')) = 'true' THEN
              UPDATE transactions SET recurrence_generated = TRUE
               WHERE id = JSON_UNQUOTE(JSON_EXTRACT(v_cell_output, '$.data.transactionId'));
              SET v_created = v_created + 1;
            END IF;
          END IF;

          SET v_date = DATE_ADD(v_date, INTERVAL 1 MONTH);
        END WHILE;
      END IF;
    END IF;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Recorrencia aplicada.',
      'data', JSON_OBJECT('filled', v_created + 0, 'removed', v_removed + 0),
      'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_planilha_lancamento_criar$$

-- pbd_id: planilha_lancamento_criar — POST /spaces/:spaceId/budget-entries. Só OWNER.
-- Novo lançamento pelo formulário: acha a linha (categoria + profile + descrição) ou cria uma,
-- grava o valor no mês e, se recorrente, replica até o mês limite.
-- Payload: category_id, profile, description?, month (AAAA-MM), amount, derived_percentage?,
-- is_recurring?, recurring_until? (AAAA-MM, obrigatório se recorrente; até 120 meses),
-- due_day? (1–31, só despesa — dia de vencimento usado nos lembretes de pagamento).
CREATE PROCEDURE sp_pbd_planilha_lancamento_criar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_category_id CHAR(36);
  DECLARE v_profile VARCHAR(2);
  DECLARE v_description VARCHAR(160);
  DECLARE v_month VARCHAR(7);
  DECLARE v_date DATE;
  DECLARE v_amount DECIMAL(15, 2);
  DECLARE v_derived_percentage VARCHAR(20);
  DECLARE v_is_recurring BOOLEAN;
  DECLARE v_until DATE;
  DECLARE v_due_day INT;
  DECLARE v_role VARCHAR(20);
  DECLARE v_category_type VARCHAR(10);
  DECLARE v_row_id CHAR(36);
  DECLARE v_cell_output JSON;
  DECLARE v_recurrence_output JSON;
  DECLARE v_filled INT DEFAULT 0;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao criar lancamento.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_category_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.category_id'));
  SET v_profile = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.profile'));
  SET v_description = NULLIF(TRIM(NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.description')), 'null')), '');
  SET v_month = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.month'));
  SET v_date = CONCAT(v_month, '-01');
  SET v_amount = CAST(NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.amount')), 'null') AS DECIMAL(15, 2));
  SET v_derived_percentage = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.derived_percentage')), 'null');
  SET v_is_recurring = COALESCE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.is_recurring')) = 'true', FALSE);
  SET v_until = CONCAT(NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.recurring_until')), 'null'), '-01');
  SET v_due_day = CAST(NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.due_day')), 'null') AS SIGNED);

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  SELECT type INTO v_category_type FROM categories
   WHERE id = v_category_id AND space_id = v_space_id AND is_archived = FALSE LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode lancar valores.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_profile NOT IN ('PF', 'PJ') OR v_date IS NULL OR v_amount IS NULL OR v_amount <= 0 THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe categoria, mes e um valor positivo.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_category_type IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'CATEGORIA_INVALIDA', 'message', 'Categoria nao encontrada neste espaco.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_category_type = 'TRANSFER' AND v_profile <> 'PJ' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'TRANSFERENCIA_SO_PJ', 'message', 'Transferencias sao lancadas na planilha PJ e entram na PF automaticamente.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_due_day IS NOT NULL AND (v_due_day < 1 OR v_due_day > 31) THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'O dia de vencimento vai de 1 a 31.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_due_day IS NOT NULL AND v_category_type <> 'EXPENSE' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'VENCIMENTO_SO_DESPESA', 'message', 'So despesas tem dia de vencimento.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_is_recurring AND (v_until IS NULL OR v_until <= v_date) THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'RECORRENCIA_SEM_LIMITE', 'message', 'Informe um mes limite depois do mes do lancamento.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_is_recurring AND v_until > DATE_ADD(v_date, INTERVAL 120 MONTH) THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'RECORRENCIA_LONGA_DEMAIS', 'message', 'A recorrencia vai no maximo ate 10 anos.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    -- Uma categoria pode ter várias linhas; a descrição distingue. Mesma categoria + mesma
    -- descrição grava o valor na linha que já existe (e atualiza a recorrência, se informada);
    -- descrição nova cria outra linha.
    SELECT id INTO v_row_id FROM budget_rows
     WHERE space_id = v_space_id AND category_id = v_category_id AND profile = v_profile
       AND source_row_id IS NULL AND description <=> v_description
     ORDER BY created_at LIMIT 1;

    IF v_row_id IS NULL THEN
      SET v_row_id = UUID();
      INSERT INTO budget_rows (id, space_id, category_id, profile, description, due_day, is_recurring, recurring_until)
        VALUES (v_row_id, v_space_id, v_category_id, v_profile, v_description, v_due_day, v_is_recurring,
                IF(v_is_recurring, v_until, NULL));
    ELSE
      UPDATE budget_rows
         SET due_day = COALESCE(v_due_day, due_day),
             is_recurring = IF(v_is_recurring, TRUE, is_recurring),
             recurring_until = IF(v_is_recurring, v_until, recurring_until)
       WHERE id = v_row_id;
    END IF;

    CALL sp_pbd_planilha_valor_definir(JSON_OBJECT(
      'usuario_id', v_usuario_id, 'space_id', v_space_id, 'row_id', v_row_id,
      'month', v_month, 'amount', CAST(v_amount AS CHAR),
      'derived_percentage', v_derived_percentage
    ), v_cell_output);

    IF JSON_UNQUOTE(JSON_EXTRACT(v_cell_output, '$.success')) <> 'true' THEN
      SET p_object_output = v_cell_output;
    ELSE
      IF v_is_recurring THEN
        CALL sp_pbd_recorrencias_gerar(
          JSON_OBJECT('row_id', v_row_id, 'usuario_id', v_usuario_id, 'from_month', v_month), v_recurrence_output);
        SET v_filled = COALESCE(JSON_EXTRACT(v_recurrence_output, '$.data.filled'), 0);
      END IF;

      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Lancamento criado.',
        'data', JSON_OBJECT('rowId', v_row_id, 'month', v_month, 'amount', CAST(v_amount AS CHAR),
                            'recurringMonths', v_filled + 0),
        'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('recorrencias_gerar', 'sp_pbd_recorrencias_gerar', 'Replica/recolhe os valores de uma linha recorrente ate o mes limite (interno).'),
  ('planilha_lancamento_criar', 'sp_pbd_planilha_lancamento_criar', 'Novo lancamento: linha + valor do mes, com recorrencia opcional (so OWNER).')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
