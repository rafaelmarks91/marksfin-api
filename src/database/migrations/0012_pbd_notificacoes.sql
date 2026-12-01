-- MarksFin — status de pagamento e lembretes de vencimento.
--
-- Uma despesa da planilha tem dia de vencimento na linha (`budget_rows.due_day`) e status por
-- mês (`transactions.paid_at`). Todo dia o agendador da API chama `notificacoes_gerar`, que cria
-- na caixa de entrada (`notifications`) os lembretes das despesas em aberto:
--   DUE_SOON  — faltam 1 a 3 dias (uma vez por despesa);
--   DUE_TODAY — vence hoje (uma vez);
--   OVERDUE   — atrasada há até 30 dias (uma vez por dia, até ser paga).
-- O envio de push (OneSignal) é feito pelo backend, que marca `pushed_at` no que conseguiu enviar.
-- Vencimento num mês com menos dias (ex.: dia 31 em fevereiro) cai no último dia do mês.

CREATE TABLE IF NOT EXISTS notifications (
  id CHAR(36) NOT NULL PRIMARY KEY,
  user_id CHAR(36) NOT NULL,
  space_id CHAR(36) NOT NULL,
  transaction_id CHAR(36) NULL,
  kind ENUM('DUE_SOON', 'DUE_TODAY', 'OVERDUE') NOT NULL,
  title VARCHAR(160) NOT NULL,
  body VARCHAR(255) NOT NULL,
  due_date DATE NULL,
  notify_date DATE NOT NULL,
  read_at DATETIME(3) NULL,
  pushed_at DATETIME(3) NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  UNIQUE KEY notifications_dedupe_unique (user_id, transaction_id, kind, notify_date),
  KEY notifications_user_idx (user_id, created_at),
  KEY notifications_unpushed_idx (pushed_at, notify_date),
  CONSTRAINT fk_notifications_user FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE,
  CONSTRAINT fk_notifications_space FOREIGN KEY (space_id) REFERENCES financial_spaces (id) ON DELETE CASCADE,
  CONSTRAINT fk_notifications_transaction FOREIGN KEY (transaction_id) REFERENCES transactions (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

DELIMITER $$

DROP PROCEDURE IF EXISTS sp_pbd_planilha_pagamento_definir$$

-- pbd_id: planilha_pagamento_definir — PUT /spaces/:spaceId/budget-entries/payment. Só OWNER.
-- Marca a despesa de uma célula como paga (ou volta pra em aberto). Ao pagar, os lembretes dela
-- são marcados como lidos.
CREATE PROCEDURE sp_pbd_planilha_pagamento_definir(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_row_id CHAR(36);
  DECLARE v_month VARCHAR(7);
  DECLARE v_paid BOOLEAN;
  DECLARE v_date DATE;
  DECLARE v_role VARCHAR(20);
  DECLARE v_transaction_id CHAR(36);
  DECLARE v_transaction_type VARCHAR(15);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao atualizar pagamento.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_row_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.row_id'));
  SET v_month = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.month'));
  SET v_paid = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.paid')) = 'true';
  SET v_date = CONCAT(v_month, '-01');

  SELECT role INTO v_role FROM space_members
   WHERE space_id = v_space_id AND user_id = v_usuario_id AND revoked_at IS NULL LIMIT 1;

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietario do espaco pode marcar pagamentos.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_row_id IS NULL OR v_date IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe a linha e um mes valido.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT id, type INTO v_transaction_id, v_transaction_type FROM transactions
     WHERE space_id = v_space_id AND budget_row_id = v_row_id AND transaction_date = v_date
       AND deleted_at IS NULL
     LIMIT 1;

    IF v_transaction_id IS NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'LANCAMENTO_NAO_ENCONTRADO', 'message', 'Lance o valor antes de marcar o pagamento.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSEIF v_transaction_type <> 'EXPENSE' THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'PAGAMENTO_SO_DESPESA', 'message', 'So despesas tem status de pagamento.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      START TRANSACTION;

      UPDATE transactions
         SET paid_at = IF(v_paid, COALESCE(paid_at, CURRENT_TIMESTAMP(3)), NULL)
       WHERE id = v_transaction_id;

      IF v_paid THEN
        UPDATE notifications SET read_at = CURRENT_TIMESTAMP(3)
         WHERE transaction_id = v_transaction_id AND read_at IS NULL;
      END IF;

      COMMIT;

      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', IF(v_paid, 'Despesa paga.', 'Despesa em aberto.'),
        'data', JSON_OBJECT('rowId', v_row_id, 'month', v_month, 'paid', (v_paid = TRUE)),
        'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_notificacoes_gerar$$

-- pbd_id: notificacoes_gerar — chamada só pelo agendador da API (não tem rota HTTP). `hoje` vem
-- do backend já no fuso America/Sao_Paulo. Cria os lembretes que ainda não existem (o índice
-- único torna a chamada idempotente) e devolve os ainda não enviados por push.
CREATE PROCEDURE sp_pbd_notificacoes_gerar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_today DATE;
  DECLARE v_created INT;
  DECLARE v_pending JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao gerar notificacoes.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_today = COALESCE(CAST(NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.hoje')), 'null') AS DATE), CURDATE());

  INSERT IGNORE INTO notifications (id, user_id, space_id, transaction_id, kind, title, body, due_date, notify_date)
  SELECT UUID(), m.user_id, d.space_id, d.transaction_id, d.kind,
         CASE d.kind
           WHEN 'DUE_SOON' THEN CONCAT(d.category_name, ' vence em ', DATE_FORMAT(d.due_date, '%d/%m'))
           WHEN 'DUE_TODAY' THEN CONCAT(d.category_name, ' vence hoje')
           ELSE CONCAT(d.category_name, ': pagamento atrasado')
         END,
         CONCAT(
           -- de_DE tem o mesmo formato do Brasil (1.234,56); o pt_BR do MariaDB não agrupa milhar.
           'R$ ', FORMAT(d.amount, 2, 'de_DE'), ' · conta ', d.profile,
           IF(d.kind = 'OVERDUE', CONCAT(' · venceu em ', DATE_FORMAT(d.due_date, '%d/%m')), ''),
           '. Marque como paga quando pagar.'
         ),
         d.due_date, d.notify_date
    FROM (
      SELECT x.*,
             CASE
               WHEN DATEDIFF(x.due_date, v_today) BETWEEN 1 AND 3 THEN 'DUE_SOON'
               WHEN DATEDIFF(x.due_date, v_today) = 0 THEN 'DUE_TODAY'
               WHEN DATEDIFF(x.due_date, v_today) BETWEEN -30 AND -1 THEN 'OVERDUE'
             END AS kind,
             -- DUE_SOON/DUE_TODAY deduplicam pela data de vencimento (um aviso só); OVERDUE pelo
             -- dia de hoje (um aviso por dia).
             IF(DATEDIFF(x.due_date, v_today) < 0, v_today, x.due_date) AS notify_date
        FROM (
          SELECT t.id AS transaction_id, t.space_id, t.profile, t.amount,
                 -- Várias linhas por categoria: a descrição identifica a conta no aviso.
                 COALESCE(NULLIF(br.description, ''), c.name) AS category_name,
                 DATE_ADD(t.transaction_date, INTERVAL LEAST(br.due_day, DAY(LAST_DAY(t.transaction_date))) - 1 DAY) AS due_date
            FROM transactions t
            JOIN budget_rows br ON br.id = t.budget_row_id
            JOIN categories c ON c.id = t.category_id
           WHERE t.account_id IS NULL AND t.deleted_at IS NULL AND t.type = 'EXPENSE'
             AND t.paid_at IS NULL AND br.due_day IS NOT NULL
        ) x
    ) d
    JOIN space_members m ON m.space_id = d.space_id AND m.role = 'OWNER' AND m.revoked_at IS NULL
    JOIN users u ON u.id = m.user_id AND u.status = 'ACTIVE'
   WHERE d.kind IS NOT NULL;

  SET v_created = ROW_COUNT();

  SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
           'id', n.id, 'userId', n.user_id, 'kind', n.kind, 'title', n.title, 'body', n.body
         ) ORDER BY n.user_id, n.due_date), JSON_ARRAY())
    INTO v_pending
    FROM notifications n
   WHERE n.pushed_at IS NULL AND n.read_at IS NULL AND n.notify_date >= v_today;

  SET p_object_output = JSON_OBJECT(
    'success', TRUE, 'code', 'SUCCESS', 'message', 'Notificacoes geradas.',
    'data', JSON_OBJECT('created', v_created + 0, 'pending', JSON_EXTRACT(v_pending, '$')),
    'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
  );
END$$

DROP PROCEDURE IF EXISTS sp_pbd_notificacoes_marcar_enviadas$$

-- pbd_id: notificacoes_marcar_enviadas — agendador, depois do push aceito pelo OneSignal.
CREATE PROCEDURE sp_pbd_notificacoes_marcar_enviadas(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_ids JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao marcar envio.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_ids = JSON_EXTRACT(p_payload, '$.ids');

  UPDATE notifications SET pushed_at = CURRENT_TIMESTAMP(3)
   WHERE pushed_at IS NULL AND JSON_CONTAINS(v_ids, JSON_QUOTE(id));

  SET p_object_output = JSON_OBJECT(
    'success', TRUE, 'code', 'SUCCESS', 'message', 'Envio registrado.',
    'data', JSON_OBJECT('updated', ROW_COUNT() + 0), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
  );
END$$

DROP PROCEDURE IF EXISTS sp_pbd_notificacoes_listar$$

-- pbd_id: notificacoes_listar — GET /notifications. As 50 mais recentes do usuário autenticado.
CREATE PROCEDURE sp_pbd_notificacoes_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_items JSON;
  DECLARE v_unread INT;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar notificacoes.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));

  SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
           'id', r.id, 'kind', r.kind, 'title', r.title, 'body', r.body,
           'dueDate', DATE_FORMAT(r.due_date, '%Y-%m-%d'),
           -- created_at é hora local do servidor do banco (-03); converte pra UTC antes do 'Z'.
           'createdAt', DATE_FORMAT(CONVERT_TZ(r.created_at, @@session.time_zone, '+00:00'), '%Y-%m-%dT%H:%i:%s.000Z'),
           'read', (r.read_at IS NOT NULL)
         ) ORDER BY r.created_at DESC), JSON_ARRAY())
    INTO v_items
    FROM (
      SELECT id, kind, title, body, due_date, created_at, read_at
        FROM notifications
       WHERE user_id = v_usuario_id
       ORDER BY created_at DESC
       LIMIT 50
    ) r;

  SELECT COUNT(*) INTO v_unread FROM notifications WHERE user_id = v_usuario_id AND read_at IS NULL;

  SET p_object_output = JSON_OBJECT(
    'success', TRUE, 'code', 'SUCCESS', 'message', 'Notificacoes listadas.',
    'data', JSON_OBJECT('items', JSON_EXTRACT(v_items, '$'), 'unreadCount', v_unread + 0),
    'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
  );
END$$

DROP PROCEDURE IF EXISTS sp_pbd_notificacoes_marcar_lidas$$

-- pbd_id: notificacoes_marcar_lidas — POST /notifications/read. Sem `notification_id`, marca
-- todas do usuário como lidas. Só mexe nas notificações do próprio usuário.
CREATE PROCEDURE sp_pbd_notificacoes_marcar_lidas(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_usuario_id CHAR(36);
  DECLARE v_notification_id CHAR(36);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao marcar notificacoes.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_usuario_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_notification_id = NULLIF(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.notification_id')), 'null');

  UPDATE notifications SET read_at = CURRENT_TIMESTAMP(3)
   WHERE user_id = v_usuario_id AND read_at IS NULL
     AND (v_notification_id IS NULL OR id = v_notification_id);

  SET p_object_output = JSON_OBJECT(
    'success', TRUE, 'code', 'SUCCESS', 'message', 'Notificacoes marcadas como lidas.',
    'data', JSON_OBJECT('updated', ROW_COUNT() + 0), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
  );
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('planilha_pagamento_definir', 'sp_pbd_planilha_pagamento_definir', 'Marca uma despesa da planilha como paga ou em aberto (so OWNER).'),
  ('notificacoes_gerar', 'sp_pbd_notificacoes_gerar', 'Gera lembretes de vencimento do dia e devolve os pendentes de push (agendador).'),
  ('notificacoes_marcar_enviadas', 'sp_pbd_notificacoes_marcar_enviadas', 'Registra o envio por push (agendador).'),
  ('notificacoes_listar', 'sp_pbd_notificacoes_listar', 'Notificacoes do usuario autenticado.'),
  ('notificacoes_marcar_lidas', 'sp_pbd_notificacoes_marcar_lidas', 'Marca uma ou todas as notificacoes do usuario como lidas.')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
