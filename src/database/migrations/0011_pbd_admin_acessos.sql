-- MarksFin — volumetria de acessos pro painel master (dashboard do admin). Conta logins reais
-- (uma linha em `sessions` por login bem-sucedido, ver sp_pbd_sessao_criar), não visitas de
-- página — é a métrica que já existe sem precisar de uma tabela de eventos nova.

DELIMITER $$

DROP PROCEDURE IF EXISTS sp_pbd_admin_acessos_obter$$

-- pbd_id: admin_acessos_obter — só admin. `dias` é o tamanho da janela da série diária
-- (padrão 14, mínimo 1, máximo 90).
CREATE PROCEDURE sp_pbd_admin_acessos_obter(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_admin_user_id CHAR(36);
  DECLARE v_is_admin BOOLEAN;
  DECLARE v_dias INT;
  DECLARE v_window_start DATE;
  DECLARE v_total_users INT;
  DECLARE v_active_users INT;
  DECLARE v_admin_count INT;
  DECLARE v_logins_today INT;
  DECLARE v_logins_last_7_days INT;
  DECLARE v_daily_logins JSON;
  DECLARE v_recent_logins JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao calcular acessos.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_admin_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.admin_user_id'));
  SET v_dias = COALESCE(JSON_EXTRACT(p_payload, '$.dias'), 14);
  IF v_dias < 1 THEN
    SET v_dias = 14;
  ELSEIF v_dias > 90 THEN
    SET v_dias = 90;
  END IF;

  SELECT is_admin INTO v_is_admin FROM users WHERE id = v_admin_user_id AND status = 'ACTIVE' LIMIT 1;

  IF v_is_admin IS NULL OR v_is_admin = FALSE THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas administradores podem ver a volumetria de acessos.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SET v_window_start = DATE_SUB(CURDATE(), INTERVAL v_dias - 1 DAY);

    SELECT COUNT(*) INTO v_total_users FROM users;
    SELECT COUNT(*) INTO v_active_users FROM users WHERE status = 'ACTIVE';
    SELECT COUNT(*) INTO v_admin_count FROM users WHERE is_admin = TRUE;
    SELECT COUNT(*) INTO v_logins_today FROM sessions WHERE DATE(created_at) = CURDATE();
    SELECT COUNT(*) INTO v_logins_last_7_days FROM sessions WHERE created_at >= DATE_SUB(NOW(), INTERVAL 7 DAY);

    -- Série diária de logins na janela (com zero nos dias sem login) — números de 0..89 cobrem
    -- o máximo de `dias` permitido.
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT('date', DATE_FORMAT(d.day, '%Y-%m-%d'), 'count', COALESCE(s.total, 0))), JSON_ARRAY())
      INTO v_daily_logins
      FROM (
        SELECT DATE_ADD(v_window_start, INTERVAL n.i DAY) AS day
          FROM (
            SELECT a.i + b.i * 10 AS i
              FROM (SELECT 0 i UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4
                    UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9) a
              CROSS JOIN (SELECT 0 i UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4
                          UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8) b
          ) n
         WHERE n.i < v_dias
      ) d
      LEFT JOIN (
        SELECT DATE(created_at) AS day, COUNT(*) AS total
          FROM sessions
         WHERE created_at >= v_window_start
         GROUP BY DATE(created_at)
      ) s ON s.day = d.day
     ORDER BY d.day;

    -- Últimos 10 logins (auditoria rápida).
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'userId', r.user_id, 'name', r.name, 'email', r.email,
             'createdAt', DATE_FORMAT(CONVERT_TZ(r.created_at, @@session.time_zone, '+00:00'), '%Y-%m-%dT%H:%i:%s.000Z')
           )), JSON_ARRAY())
      INTO v_recent_logins
      FROM (
        SELECT s.user_id, u.name, u.email, s.created_at
          FROM sessions s
          JOIN users u ON u.id = s.user_id
         ORDER BY s.created_at DESC
         LIMIT 10
      ) r;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Volumetria calculada.',
      'data', JSON_OBJECT(
        'totalUsers', v_total_users + 0,
        'activeUsers', v_active_users + 0,
        'adminCount', v_admin_count + 0,
        'loginsToday', v_logins_today + 0,
        'loginsLast7Days', v_logins_last_7_days + 0,
        'dailyLogins', JSON_EXTRACT(v_daily_logins, '$'),
        'recentLogins', JSON_EXTRACT(v_recent_logins, '$')
      ),
      'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('admin_acessos_obter', 'sp_pbd_admin_acessos_obter', 'Volumetria de acessos: totais de usuarios e serie diaria de logins (so admin).')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
