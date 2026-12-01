-- MarksFin — fluxo mensal PJ→PF.
--
-- Só existem duas contas: PJ e PF. Por mês:
--   PJ: saldo inicial + receitas − despesas − transferências para a PF = saldo final
--   PF: saldo inicial + transferências recebidas + receitas − despesas = saldo final
-- A transferência é um único lançamento TRANSFER_OUT na PJ; a PF o lê como entrada. O saldo
-- final de um mês é o inicial do seguinte (acumula desde o primeiro lançamento).
-- Só lançamentos da planilha entram (account_id NULL).

DELIMITER $$

DROP PROCEDURE IF EXISTS sp_pbd_resumo_mensal_obter$$

-- pbd_id: resumo_mensal_obter — GET /spaces/:spaceId/monthly-summary?from=&to=. Um item por
-- mês do intervalo (máx. 36 meses), com os números das duas contas.
CREATE PROCEDURE sp_pbd_resumo_mensal_obter(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_from_month VARCHAR(7);
  DECLARE v_to_month VARCHAR(7);
  DECLARE v_from_date DATE;
  DECLARE v_to_date DATE;
  DECLARE v_month_count INT;
  DECLARE v_membro CHAR(36);
  DECLARE v_pj_opening DECIMAL(15, 2);
  DECLARE v_pf_opening DECIMAL(15, 2);
  DECLARE v_pj_open_before DECIMAL(15, 2);
  DECLARE v_pf_open_before DECIMAL(15, 2);
  DECLARE v_months JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao montar resumo mensal.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_from_month = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.from'));
  SET v_to_month = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.to'));
  SET v_from_date = CONCAT(v_from_month, '-01');
  SET v_to_date = LAST_DAY(CONCAT(v_to_month, '-01'));
  SET v_month_count = PERIOD_DIFF(DATE_FORMAT(v_to_date, '%Y%m'), DATE_FORMAT(v_from_date, '%Y%m')) + 1;

  SELECT id INTO v_membro FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_membro IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'SPACE_ACCESS_DENIED', 'message', 'Voce nao tem acesso a este espaco.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_from_date IS NULL OR v_to_date IS NULL OR v_month_count < 1 OR v_month_count > 36 THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe um intervalo de 1 a 36 meses (AAAA-MM).',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT
      COALESCE(SUM(CASE WHEN profile = 'PJ' AND type = 'INCOME' THEN amount
                        WHEN profile = 'PJ' AND type IN ('EXPENSE', 'TRANSFER_OUT') THEN -amount ELSE 0 END), 0),
      COALESCE(SUM(CASE WHEN profile = 'PJ' AND type = 'TRANSFER_OUT' THEN amount
                        WHEN profile = 'PF' AND type = 'INCOME' THEN amount
                        WHEN profile = 'PF' AND type = 'EXPENSE' THEN -amount ELSE 0 END), 0),
      -- Despesas ainda não pagas de meses anteriores ao período (entram no acumulado em aberto).
      COALESCE(SUM(CASE WHEN profile = 'PJ' AND type = 'EXPENSE' AND paid_at IS NULL THEN amount ELSE 0 END), 0),
      COALESCE(SUM(CASE WHEN profile = 'PF' AND type = 'EXPENSE' AND paid_at IS NULL THEN amount ELSE 0 END), 0)
      INTO v_pj_opening, v_pf_opening, v_pj_open_before, v_pf_open_before
      FROM transactions
     WHERE space_id = v_space_id AND account_id IS NULL AND deleted_at IS NULL
       AND transaction_date < v_from_date;

    SELECT JSON_ARRAYAGG(JSON_OBJECT(
             'month', DATE_FORMAT(r.month_start, '%Y-%m'),
             'pj', JSON_OBJECT(
               'opening', CAST(r.pj_closing - r.pj_net AS CHAR),
               'income', CAST(r.pj_income AS CHAR),
               'expense', CAST(r.pj_expense AS CHAR),
               'transfer', CAST(r.transfer AS CHAR),
               'result', CAST(r.pj_net AS CHAR),
               'closing', CAST(r.pj_closing AS CHAR),
               -- Saldo só com as despesas pagas: `closing` + o que ainda está em aberto até o mês.
               'expenseOpen', CAST(r.pj_open AS CHAR),
               'openAccumulated', CAST(r.pj_open_acc AS CHAR),
               'closingPaid', CAST(r.pj_closing + r.pj_open_acc AS CHAR)
             ),
             'pf', JSON_OBJECT(
               'opening', CAST(r.pf_closing - r.pf_net AS CHAR),
               'transferIn', CAST(r.transfer AS CHAR),
               'income', CAST(r.pf_income AS CHAR),
               'expense', CAST(r.pf_expense AS CHAR),
               'result', CAST(r.pf_net AS CHAR),
               'closing', CAST(r.pf_closing AS CHAR),
               'expenseOpen', CAST(r.pf_open AS CHAR),
               'openAccumulated', CAST(r.pf_open_acc AS CHAR),
               'closingPaid', CAST(r.pf_closing + r.pf_open_acc AS CHAR)
             )
           ) ORDER BY r.month_start)
      INTO v_months
      FROM (
        SELECT g.month_start, g.pj_income, g.pj_expense, g.transfer, g.pf_income, g.pf_expense,
               g.pj_net, g.pf_net, g.pj_open, g.pf_open,
               v_pj_opening + SUM(g.pj_net) OVER (ORDER BY g.month_start) AS pj_closing,
               v_pf_opening + SUM(g.pf_net) OVER (ORDER BY g.month_start) AS pf_closing,
               v_pj_open_before + SUM(g.pj_open) OVER (ORDER BY g.month_start) AS pj_open_acc,
               v_pf_open_before + SUM(g.pf_open) OVER (ORDER BY g.month_start) AS pf_open_acc
          FROM (
            SELECT m.month_start,
                   COALESCE(t.pj_income, 0) AS pj_income,
                   COALESCE(t.pj_expense, 0) AS pj_expense,
                   COALESCE(t.transfer, 0) AS transfer,
                   COALESCE(t.pf_income, 0) AS pf_income,
                   COALESCE(t.pf_expense, 0) AS pf_expense,
                   COALESCE(t.pj_open, 0) AS pj_open,
                   COALESCE(t.pf_open, 0) AS pf_open,
                   COALESCE(t.pj_income, 0) - COALESCE(t.pj_expense, 0) - COALESCE(t.transfer, 0) AS pj_net,
                   COALESCE(t.transfer, 0) + COALESCE(t.pf_income, 0) - COALESCE(t.pf_expense, 0) AS pf_net
              FROM (
                SELECT DATE_ADD(v_from_date, INTERVAL n.i MONTH) AS month_start
                  FROM (
                    SELECT a.i + b.i * 10 AS i
                      FROM (SELECT 0 i UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4
                            UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9) a
                      CROSS JOIN (SELECT 0 i UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3) b
                  ) n
                 WHERE n.i < v_month_count
              ) m
              LEFT JOIN (
                SELECT DATE_FORMAT(transaction_date, '%Y-%m-01') AS month_start,
                       SUM(CASE WHEN profile = 'PJ' AND type = 'INCOME' THEN amount ELSE 0 END) AS pj_income,
                       SUM(CASE WHEN profile = 'PJ' AND type = 'EXPENSE' THEN amount ELSE 0 END) AS pj_expense,
                       SUM(CASE WHEN profile = 'PJ' AND type = 'TRANSFER_OUT' THEN amount ELSE 0 END) AS transfer,
                       SUM(CASE WHEN profile = 'PF' AND type = 'INCOME' THEN amount ELSE 0 END) AS pf_income,
                       SUM(CASE WHEN profile = 'PF' AND type = 'EXPENSE' THEN amount ELSE 0 END) AS pf_expense,
                       SUM(CASE WHEN profile = 'PJ' AND type = 'EXPENSE' AND paid_at IS NULL THEN amount ELSE 0 END) AS pj_open,
                       SUM(CASE WHEN profile = 'PF' AND type = 'EXPENSE' AND paid_at IS NULL THEN amount ELSE 0 END) AS pf_open
                  FROM transactions
                 WHERE space_id = v_space_id AND account_id IS NULL AND deleted_at IS NULL
                   AND transaction_date BETWEEN v_from_date AND v_to_date
                 GROUP BY DATE_FORMAT(transaction_date, '%Y-%m-01')
              ) t ON t.month_start = m.month_start
          ) g
      ) r;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Resumo mensal calculado.',
      'data', JSON_OBJECT('months', JSON_EXTRACT(v_months, '$')),
      'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_dashboard_obter$$

-- pbd_id: dashboard_obter — GET /spaces/:spaceId/dashboard?month=. Despesas do mês por
-- categoria, separadas por conta. Os totais e saldos vêm de resumo_mensal_obter.
CREATE PROCEDURE sp_pbd_dashboard_obter(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_month VARCHAR(7);
  DECLARE v_membro CHAR(36);
  DECLARE v_month_start DATE;
  DECLARE v_pj_breakdown JSON;
  DECLARE v_pf_breakdown JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao montar dashboard.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_month = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.month'));
  SET v_month_start = CONCAT(v_month, '-01');

  SELECT id INTO v_membro FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_membro IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'SPACE_ACCESS_DENIED', 'message', 'Voce nao tem acesso a este espaco.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_month_start IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe o mes (AAAA-MM).',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'categoryId', c.id, 'name', c.name, 'icon', c.icon, 'color', c.color, 'amount', CAST(x.total AS CHAR)
           ) ORDER BY x.total DESC), JSON_ARRAY())
      INTO v_pj_breakdown
      FROM (
        SELECT category_id, SUM(amount) AS total
          FROM transactions
         WHERE space_id = v_space_id AND account_id IS NULL AND deleted_at IS NULL
           AND profile = 'PJ' AND type = 'EXPENSE' AND transaction_date = v_month_start
         GROUP BY category_id
      ) x
      JOIN categories c ON c.id = x.category_id;

    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'categoryId', c.id, 'name', c.name, 'icon', c.icon, 'color', c.color, 'amount', CAST(x.total AS CHAR)
           ) ORDER BY x.total DESC), JSON_ARRAY())
      INTO v_pf_breakdown
      FROM (
        SELECT category_id, SUM(amount) AS total
          FROM transactions
         WHERE space_id = v_space_id AND account_id IS NULL AND deleted_at IS NULL
           AND profile = 'PF' AND type = 'EXPENSE' AND transaction_date = v_month_start
         GROUP BY category_id
      ) x
      JOIN categories c ON c.id = x.category_id;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Dashboard calculado.',
      'data', JSON_OBJECT(
        'month', v_month,
        'expenseByCategory', JSON_OBJECT(
          'pj', JSON_EXTRACT(v_pj_breakdown, '$'),
          'pf', JSON_EXTRACT(v_pf_breakdown, '$')
        )
      ),
      'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('resumo_mensal_obter', 'sp_pbd_resumo_mensal_obter', 'Fluxo mensal PJ->PF: receitas, despesas, transferencias e saldo acumulado de cada conta.'),
  ('dashboard_obter', 'sp_pbd_dashboard_obter', 'Despesas do mes por categoria, separadas por conta (PJ e PF).')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
