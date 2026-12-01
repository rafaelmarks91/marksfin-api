-- MarksFin — PBDs do módulo de investimentos, fase 1 (catálogo, operações, posição, cotações).
--
-- Regras em marksfin-app/MODULO-INVESTIMENTOS.md §5. Tabelas em 0016_investimentos.sql.
--
-- Roteiro de validação em src/database/validation/investimentos_fase1.sql (backend-backlog.md,
-- seção Investimentos).
--
-- Convenções deste arquivo:
--   * entrada em snake_case no payload (`usuario_id`, `space_id`, ...), saída em snake_case no
--     `data` — o backend converte para camelCase do contrato, como nos outros módulos,
--   * números saem como string: dinheiro com 2 casas, quantidade e preço sem zeros à direita,
--   * listas JSON aninhadas passam por JSON_EXTRACT(..., '$') para não virarem string escapada,
--   * variável inteira local entra no JSON como `v + 0` — o MariaDB 11.8 serializa a variável
--     pura como string ("1"),
--   * nunca `SELECT ... INTO` que possa não achar linha: a condição NOT FOUND sobe para quem
--     chamou e pode disparar o handler de cursor dele. Busca opcional usa `SET v = (SELECT ...)`,
--   * comentários nunca terminam linha com ponto e vírgula — o runner de migração corta ali.

DELIMITER $$

-- ---------------------------------------------------------------------------------------------
-- Auxiliares (não ficam em sys_pbd_ctrl, só são chamadas por outras procedures)
-- ---------------------------------------------------------------------------------------------

DROP PROCEDURE IF EXISTS sp_inv_papel$$

-- Papel ativo do usuário no espaço (OWNER, VIEWER) ou NULL se não for membro ativo (ADR-002).
CREATE PROCEDURE sp_inv_papel(IN p_space_id CHAR(36), IN p_user_id CHAR(36), OUT p_role VARCHAR(10))
BEGIN
  SET p_role = (
    SELECT sm.role
      FROM space_members sm
      JOIN users u ON u.id = sm.user_id
     WHERE sm.space_id = p_space_id
       AND sm.user_id = p_user_id
       AND sm.revoked_at IS NULL
       AND u.status = 'ACTIVE'
     LIMIT 1
  );
END$$

DROP PROCEDURE IF EXISTS sp_inv_calcular$$

-- Reprocessa o histórico de operações do espaço (de um ativo, ou de todos com p_asset_id NULL)
-- até p_ate e deixa o resultado em duas tabelas temporárias da conexão:
--   tmp_inv_pos        — por ativo: quantidade, custo total e resultado realizado
--   tmp_inv_pos_conta  — por ativo e conta de custódia: quantidade
-- Ordem no mesmo dia: entradas antes de saídas. Se alguma saída deixar a quantidade negativa
-- (no total ou numa corretora), para e devolve p_erro = 'QUANTIDADE_INSUFICIENTE'.
CREATE PROCEDURE sp_inv_calcular(
  IN p_space_id CHAR(36),
  IN p_asset_id CHAR(36),
  IN p_ate DATE,
  OUT p_erro VARCHAR(40),
  OUT p_erro_asset_id CHAR(36)
)
BEGIN
  DECLARE v_done BOOLEAN DEFAULT FALSE;
  DECLARE v_asset_id CHAR(36);
  DECLARE v_account_id CHAR(36);
  DECLARE v_type VARCHAR(20);
  DECLARE v_quantity DECIMAL(24, 8);
  DECLARE v_gross DECIMAL(15, 2);
  DECLARE v_fees DECIMAL(15, 2);
  DECLARE v_cur_asset CHAR(36) DEFAULT NULL;
  DECLARE v_qty DECIMAL(24, 8) DEFAULT 0;
  DECLARE v_cost DECIMAL(24, 8) DEFAULT 0;
  DECLARE v_realized DECIMAL(24, 8) DEFAULT 0;
  DECLARE v_cost_out DECIMAL(24, 8) DEFAULT 0;
  DECLARE v_account_qty DECIMAL(24, 8) DEFAULT 0;

  DECLARE c_ops CURSOR FOR
    SELECT o.asset_id, o.account_id, o.type, o.quantity, o.gross_amount, o.fees
      FROM investment_operations o
     WHERE o.space_id = p_space_id
       AND o.deleted_at IS NULL
       AND (p_asset_id IS NULL OR o.asset_id = p_asset_id)
       AND o.trade_date <= p_ate
     ORDER BY o.asset_id,
              o.trade_date,
              CASE WHEN o.type IN ('BUY', 'SUBSCRIPTION', 'TRANSFER_IN') THEN 1 ELSE 2 END,
              o.created_at,
              o.id;

  DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = TRUE;

  SET p_erro = NULL;
  SET p_erro_asset_id = NULL;

  DROP TEMPORARY TABLE IF EXISTS tmp_inv_pos;
  CREATE TEMPORARY TABLE tmp_inv_pos (
    asset_id CHAR(36) NOT NULL PRIMARY KEY,
    quantity DECIMAL(24, 8) NOT NULL,
    cost DECIMAL(24, 8) NOT NULL,
    realized DECIMAL(24, 8) NOT NULL,
    last_price DECIMAL(20, 8) NULL,
    last_price_date DATE NULL,
    market_value DECIMAL(24, 8) NULL,
    price_stale TINYINT NOT NULL DEFAULT 0
  );

  DROP TEMPORARY TABLE IF EXISTS tmp_inv_pos_conta;
  CREATE TEMPORARY TABLE tmp_inv_pos_conta (
    asset_id CHAR(36) NOT NULL,
    account_id CHAR(36) NOT NULL,
    quantity DECIMAL(24, 8) NOT NULL,
    PRIMARY KEY (asset_id, account_id)
  );

  OPEN c_ops;

  ops_loop: LOOP
    FETCH c_ops INTO v_asset_id, v_account_id, v_type, v_quantity, v_gross, v_fees;
    IF v_done THEN
      LEAVE ops_loop;
    END IF;

    IF v_cur_asset IS NULL OR v_cur_asset <> v_asset_id THEN
      IF v_cur_asset IS NOT NULL THEN
        INSERT INTO tmp_inv_pos (asset_id, quantity, cost, realized)
        VALUES (v_cur_asset, v_qty, v_cost, v_realized);
      END IF;
      SET v_cur_asset = v_asset_id;
      SET v_qty = 0;
      SET v_cost = 0;
      SET v_realized = 0;
    END IF;

    IF v_type IN ('BUY', 'SUBSCRIPTION') THEN
      -- Compra: o custo inclui as taxas.
      SET v_cost = v_cost + v_gross + v_fees;
      SET v_qty = v_qty + v_quantity;
      INSERT INTO tmp_inv_pos_conta (asset_id, account_id, quantity)
      VALUES (v_asset_id, v_account_id, v_quantity)
      ON DUPLICATE KEY UPDATE quantity = quantity + VALUES(quantity);

    ELSEIF v_type = 'TRANSFER_IN' THEN
      -- Entrada de custódia: com valor informado é entrada externa (custo = valor + taxas).
      -- Sem valor é a outra ponta de uma transferência entre corretoras e entra pelo preço
      -- médio atual, sem mudar o preço médio.
      IF v_gross > 0 THEN
        SET v_cost = v_cost + v_gross + v_fees;
      ELSEIF v_qty > 0 THEN
        SET v_cost = v_cost + v_cost * v_quantity / v_qty;
      END IF;
      SET v_qty = v_qty + v_quantity;
      INSERT INTO tmp_inv_pos_conta (asset_id, account_id, quantity)
      VALUES (v_asset_id, v_account_id, v_quantity)
      ON DUPLICATE KEY UPDATE quantity = quantity + VALUES(quantity);

    ELSE
      -- Saídas: SELL, TRANSFER_OUT, REDEMPTION, MATURITY.
      IF v_quantity > v_qty THEN
        SET p_erro = 'QUANTIDADE_INSUFICIENTE';
        SET p_erro_asset_id = v_asset_id;
        LEAVE ops_loop;
      END IF;

      INSERT INTO tmp_inv_pos_conta (asset_id, account_id, quantity)
      VALUES (v_asset_id, v_account_id, -v_quantity)
      ON DUPLICATE KEY UPDATE quantity = quantity + VALUES(quantity);

      SET v_account_qty = (
        SELECT pc.quantity FROM tmp_inv_pos_conta pc
         WHERE pc.asset_id = v_asset_id AND pc.account_id = v_account_id
      );
      IF v_account_qty < 0 THEN
        SET p_erro = 'QUANTIDADE_INSUFICIENTE';
        SET p_erro_asset_id = v_asset_id;
        LEAVE ops_loop;
      END IF;

      -- Sai pelo preço médio: custo proporcional à quantidade. Vender não muda o preço médio.
      SET v_cost_out = v_cost * v_quantity / v_qty;
      IF v_type IN ('SELL', 'REDEMPTION', 'MATURITY') THEN
        SET v_realized = v_realized + v_gross - v_fees - v_cost_out;
      END IF;
      SET v_qty = v_qty - v_quantity;
      IF v_qty = 0 THEN
        SET v_cost = 0;
      ELSE
        SET v_cost = v_cost - v_cost_out;
      END IF;
    END IF;
  END LOOP;

  CLOSE c_ops;

  IF p_erro IS NULL AND v_cur_asset IS NOT NULL THEN
    INSERT INTO tmp_inv_pos (asset_id, quantity, cost, realized)
    VALUES (v_cur_asset, v_qty, v_cost, v_realized);
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_inv_valorizar$$

-- sp_inv_calcular para todos os ativos + último preço até p_date, valor de mercado e aviso de
-- preço desatualizado. Sem preço, o valor de mercado é o custo (o ativo não "some" da carteira).
-- Preço de fonte pública com mais de 7 dias também marca price_stale. Ativo com preço manual só
-- é marcado quando não tem preço nenhum.
CREATE PROCEDURE sp_inv_valorizar(
  IN p_space_id CHAR(36),
  IN p_date DATE,
  OUT p_erro VARCHAR(40),
  OUT p_erro_asset_id CHAR(36)
)
BEGIN
  CALL sp_inv_calcular(p_space_id, NULL, p_date, p_erro, p_erro_asset_id);

  IF p_erro IS NULL THEN
    UPDATE tmp_inv_pos t
       SET t.last_price_date = (
         SELECT MAX(ap.price_date) FROM asset_prices ap
          WHERE ap.asset_id = t.asset_id AND ap.price_date <= p_date
       );

    UPDATE tmp_inv_pos t
       SET t.last_price = (
         SELECT ap.close_price FROM asset_prices ap
          WHERE ap.asset_id = t.asset_id AND ap.price_date = t.last_price_date
       );

    UPDATE tmp_inv_pos t
      JOIN assets a ON a.id = t.asset_id
       SET t.market_value = IF(t.last_price IS NULL, t.cost, t.quantity * t.last_price),
           t.price_stale = IF(
             t.quantity > 0 AND (
               t.last_price IS NULL
               OR (a.price_source <> 'MANUAL' AND t.last_price_date < p_date - INTERVAL 7 DAY)
             ), 1, 0);
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_inv_operacao_json$$

-- Objeto JSON de uma operação, no mesmo formato da listagem.
CREATE PROCEDURE sp_inv_operacao_json(IN p_operation_id CHAR(36), OUT p_json JSON)
BEGIN
  SET p_json = (
    SELECT JSON_OBJECT(
             'id', o.id,
             'account_id', o.account_id,
             'account_name', ac.name,
             'asset_id', o.asset_id,
             'asset_code', a.code,
             'asset_name', a.name,
             'asset_class', a.asset_class,
             'type', o.type,
             'trade_date', DATE_FORMAT(o.trade_date, '%Y-%m-%d'),
             'settlement_date', DATE_FORMAT(o.settlement_date, '%Y-%m-%d'),
             'quantity', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(o.quantity AS CHAR))),
             'unit_price', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(o.unit_price AS CHAR))),
             'gross_amount', CAST(o.gross_amount AS CHAR),
             'fees', CAST(o.fees AS CHAR),
             'withholding_tax', CAST(o.withholding_tax AS CHAR),
             'notes', o.notes,
             'source', IF(o.import_batch_id IS NULL AND o.source_row_hash IS NULL, 'MANUAL', 'IMPORT'),
             'created_at', DATE_FORMAT(o.created_at, '%Y-%m-%dT%H:%i:%s.000Z')
           )
      FROM investment_operations o
      JOIN assets a ON a.id = o.asset_id
      JOIN accounts ac ON ac.id = o.account_id
     WHERE o.id = p_operation_id
  );
END$$

DROP PROCEDURE IF EXISTS sp_inv_ativo_json$$

-- Objeto JSON de um ativo do catálogo.
CREATE PROCEDURE sp_inv_ativo_json(IN p_asset_id CHAR(36), OUT p_json JSON)
BEGIN
  SET p_json = (
    SELECT JSON_OBJECT(
             'id', a.id,
             'code', a.code,
             'name', a.name,
             'asset_class', a.asset_class,
             'price_source', a.price_source,
             'is_global', IF(a.space_id IS NULL, 1, 0),
             'isin', a.isin,
             'maturity_date', DATE_FORMAT(a.maturity_date, '%Y-%m-%d'),
             'indexer', a.indexer,
             'indexer_rate', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(a.indexer_rate AS CHAR)))
           )
      FROM assets a
     WHERE a.id = p_asset_id
  );
END$$

-- ---------------------------------------------------------------------------------------------
-- Catálogo de ativos
-- ---------------------------------------------------------------------------------------------

DROP PROCEDURE IF EXISTS sp_pbd_ativos_buscar$$

-- pbd_id: ativos_buscar — membro do espaço. Ativos globais + privados do espaço, por código
-- (prefixo) ou nome (trecho). Código exato vem primeiro.
CREATE PROCEDURE sp_pbd_ativos_buscar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_search VARCHAR(80);
  DECLARE v_like VARCHAR(200);
  DECLARE v_limit INT;
  DECLARE v_role VARCHAR(10);
  DECLARE v_assets JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao buscar ativos.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_search = NULLIF(UPPER(TRIM(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.search')))), '');
  SET v_limit = LEAST(GREATEST(COALESCE(CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.limit')) AS UNSIGNED), 20), 1), 50);
  SET v_like = REPLACE(REPLACE(REPLACE(v_search, '\\', '\\\\'), '%', '\\%'), '_', '\\_');

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);

  IF v_role IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Você não tem acesso a este espaço.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'id', s.id,
             'code', s.code,
             'name', s.name,
             'asset_class', s.asset_class,
             'price_source', s.price_source,
             'is_global', s.is_global,
             'isin', s.isin,
             'maturity_date', DATE_FORMAT(s.maturity_date, '%Y-%m-%d'),
             'indexer', s.indexer,
             'indexer_rate', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(s.indexer_rate AS CHAR)))
           ) ORDER BY s.rn), JSON_ARRAY())
      INTO v_assets
      FROM (
        SELECT a.id, a.code, a.name, a.asset_class, a.price_source, a.isin, a.maturity_date,
               a.indexer, a.indexer_rate, IF(a.space_id IS NULL, 1, 0) AS is_global,
               ROW_NUMBER() OVER (ORDER BY IF(a.code = v_search, 0, 1), a.code, a.id) AS rn
          FROM assets a
         WHERE a.is_active = TRUE
           AND (a.space_id IS NULL OR a.space_id = v_space_id)
           AND (
             v_search IS NULL
             OR a.code LIKE CONCAT(v_like, '%')
             OR UPPER(a.name) LIKE CONCAT('%', v_like, '%')
           )
      ) s
     WHERE s.rn <= v_limit;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Ativos encontrados.',
      'data', JSON_OBJECT('assets', JSON_EXTRACT(v_assets, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_ativo_cadastrar$$

-- pbd_id: ativo_cadastrar — só OWNER. Ações, FIIs, ETFs, BDRs, Tesouro e fundos entram no
-- catálogo global (o código é público e o preço vem de fonte pública). Se o código já existe no
-- catálogo global, devolve o existente com meta.created = 0 em vez de duplicar. Renda fixa
-- privada e "outros" são ativos privados do espaço, com preço manual.
CREATE PROCEDURE sp_pbd_ativo_cadastrar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_code VARCHAR(40);
  DECLARE v_name VARCHAR(160);
  DECLARE v_class VARCHAR(20);
  DECLARE v_isin CHAR(12);
  DECLARE v_cnpj CHAR(14);
  DECLARE v_maturity DATE;
  DECLARE v_indexer VARCHAR(10);
  DECLARE v_indexer_rate DECIMAL(9, 4);
  DECLARE v_source VARCHAR(20);
  DECLARE v_asset_id CHAR(36);
  DECLARE v_created TINYINT DEFAULT 0;
  DECLARE v_asset JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao cadastrar ativo.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_code = NULLIF(UPPER(TRIM(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.code')))), '');
  SET v_name = NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.name'))), '');
  SET v_class = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.asset_class'));
  SET v_isin = NULLIF(UPPER(TRIM(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.isin')))), '');
  SET v_cnpj = NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.cnpj'))), '');
  SET v_maturity = STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.maturity_date')), '%Y-%m-%d');
  SET v_indexer = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.indexer'));
  SET v_indexer_rate = CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.indexer_rate')) AS DECIMAL(9, 4));

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietário pode cadastrar ativos.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_code IS NULL OR v_name IS NULL
      OR v_class IS NULL OR v_class NOT IN ('STOCK', 'FII', 'ETF', 'BDR', 'TREASURY', 'FIXED_INCOME', 'FUND', 'OTHER') THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe código, nome e classe do ativo.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_indexer IS NOT NULL AND v_indexer NOT IN ('PRE', 'CDI', 'SELIC', 'IPCA') THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_INVALIDOS', 'message', 'Indexador inválido.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_class IN ('STOCK', 'FII', 'ETF', 'BDR', 'TREASURY', 'FUND') THEN
    SET v_asset_id = (SELECT a.id FROM assets a WHERE a.space_id IS NULL AND a.global_flag = 1 AND a.code = v_code LIMIT 1);

    IF v_asset_id IS NULL THEN
      SET v_source = CASE v_class WHEN 'TREASURY' THEN 'TESOURO' WHEN 'FUND' THEN 'CVM' ELSE 'B3_COTAHIST' END;
      SET v_asset_id = UUID();
      SET v_created = 1;

      START TRANSACTION;
      INSERT INTO assets (id, space_id, global_flag, code, name, asset_class, isin, cnpj, price_source, maturity_date)
      VALUES (v_asset_id, NULL, 1, v_code, v_name, v_class, v_isin, v_cnpj, v_source, v_maturity);
      INSERT INTO audit_logs (space_id, actor_user_id, action, entity_type, entity_id, metadata)
      VALUES (v_space_id, v_user_id, 'asset.created', 'asset', v_asset_id, JSON_OBJECT('code', v_code, 'scope', 'GLOBAL'));
      COMMIT;
    END IF;

    CALL sp_inv_ativo_json(v_asset_id, v_asset);
    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS',
      'message', IF(v_created = 1, 'Ativo cadastrado.', 'Ativo já existia no catálogo.'),
      'data', JSON_OBJECT('asset', JSON_EXTRACT(v_asset, '$')), 'errors', JSON_ARRAY(),
      'meta', JSON_OBJECT('created', v_created + 0)
    );
  ELSEIF EXISTS (SELECT 1 FROM assets a WHERE a.space_id = v_space_id AND a.code = v_code) THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ATIVO_JA_CADASTRADO', 'message', 'Já existe um ativo com este código no espaço.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SET v_asset_id = UUID();

    START TRANSACTION;
    INSERT INTO assets (id, space_id, global_flag, code, name, asset_class, isin, cnpj, price_source,
                        maturity_date, indexer, indexer_rate)
    VALUES (v_asset_id, v_space_id, NULL, v_code, v_name, v_class, v_isin, v_cnpj, 'MANUAL',
            v_maturity, v_indexer, v_indexer_rate);
    INSERT INTO audit_logs (space_id, actor_user_id, action, entity_type, entity_id, metadata)
    VALUES (v_space_id, v_user_id, 'asset.created', 'asset', v_asset_id, JSON_OBJECT('code', v_code, 'scope', 'SPACE'));
    COMMIT;

    CALL sp_inv_ativo_json(v_asset_id, v_asset);
    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Ativo cadastrado.',
      'data', JSON_OBJECT('asset', JSON_EXTRACT(v_asset, '$')), 'errors', JSON_ARRAY(),
      'meta', JSON_OBJECT('created', 1)
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_ativo_preco_manual$$

-- pbd_id: ativo_preco_manual — só OWNER, só para ativo privado do próprio espaço (ativo global
-- tem preço de fonte pública e não aceita preço manual).
CREATE PROCEDURE sp_pbd_ativo_preco_manual(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_asset_id CHAR(36);
  DECLARE v_found CHAR(36);
  DECLARE v_date DATE;
  DECLARE v_price DECIMAL(20, 8);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao registrar preço.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_asset_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.asset_id'));
  SET v_date = STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.price_date')), '%Y-%m-%d');
  SET v_price = CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.close_price')) AS DECIMAL(20, 8));

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);
  SET v_found = (SELECT a.id FROM assets a WHERE a.id = v_asset_id AND a.space_id = v_space_id LIMIT 1);

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietário pode registrar preços.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_found IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ATIVO_NAO_ENCONTRADO', 'message', 'Ativo privado não encontrado neste espaço.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_date IS NULL OR v_price IS NULL OR v_price <= 0 THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe data e preço maior que zero.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    INSERT INTO asset_prices (asset_id, price_date, close_price, source)
    VALUES (v_asset_id, v_date, v_price, 'MANUAL')
    ON DUPLICATE KEY UPDATE close_price = VALUES(close_price), source = VALUES(source);

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Preço registrado.',
      'data', JSON_OBJECT(
        'asset_id', v_asset_id,
        'price_date', DATE_FORMAT(v_date, '%Y-%m-%d'),
        'close_price', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(v_price AS CHAR)))
      ),
      'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

-- ---------------------------------------------------------------------------------------------
-- Operações
-- ---------------------------------------------------------------------------------------------

DROP PROCEDURE IF EXISTS sp_pbd_operacoes_listar$$

-- pbd_id: operacoes_listar — membro do espaço. Filtros opcionais asset_id, account_id, type,
-- date_from, date_to. Paginação por cursor (trade_date DESC, id DESC): o backend devolve
-- next_cursor opaco e o reenvia como cursor_date + cursor_id.
CREATE PROCEDURE sp_pbd_operacoes_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_asset_id CHAR(36);
  DECLARE v_account_id CHAR(36);
  DECLARE v_type VARCHAR(20);
  DECLARE v_from DATE;
  DECLARE v_to DATE;
  DECLARE v_cursor_date DATE;
  DECLARE v_cursor_id CHAR(36);
  DECLARE v_limit INT;
  DECLARE v_items JSON;
  DECLARE v_has_more TINYINT DEFAULT 0;
  DECLARE v_next_date DATE;
  DECLARE v_next_id CHAR(36);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar operações.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_asset_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.asset_id'));
  SET v_account_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.account_id'));
  SET v_type = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.type'));
  SET v_from = STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.date_from')), '%Y-%m-%d');
  SET v_to = STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.date_to')), '%Y-%m-%d');
  SET v_cursor_date = STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.cursor_date')), '%Y-%m-%d');
  SET v_cursor_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.cursor_id'));
  SET v_limit = LEAST(GREATEST(COALESCE(CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.limit')) AS UNSIGNED), 50), 1), 200);

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);

  IF v_role IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Você não tem acesso a este espaço.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    DROP TEMPORARY TABLE IF EXISTS tmp_inv_ops_page;
    CREATE TEMPORARY TABLE tmp_inv_ops_page AS
      SELECT s.id, s.trade_date, s.rn
        FROM (
          SELECT o.id, o.trade_date,
                 ROW_NUMBER() OVER (ORDER BY o.trade_date DESC, o.id DESC) AS rn
            FROM investment_operations o
           WHERE o.space_id = v_space_id
             AND o.deleted_at IS NULL
             AND (v_asset_id IS NULL OR o.asset_id = v_asset_id)
             AND (v_account_id IS NULL OR o.account_id = v_account_id)
             AND (v_type IS NULL OR o.type = v_type)
             AND (v_from IS NULL OR o.trade_date >= v_from)
             AND (v_to IS NULL OR o.trade_date <= v_to)
             AND (
               v_cursor_date IS NULL
               OR o.trade_date < v_cursor_date
               OR (o.trade_date = v_cursor_date AND o.id < v_cursor_id)
             )
        ) s
       WHERE s.rn <= v_limit + 1;

    SET v_has_more = IF(EXISTS (SELECT 1 FROM tmp_inv_ops_page WHERE rn > v_limit), 1, 0);
    SET v_next_date = (SELECT p.trade_date FROM tmp_inv_ops_page p WHERE p.rn = v_limit);
    SET v_next_id = (SELECT p.id FROM tmp_inv_ops_page p WHERE p.rn = v_limit);

    SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
             'id', o.id,
             'account_id', o.account_id,
             'account_name', ac.name,
             'asset_id', o.asset_id,
             'asset_code', a.code,
             'asset_name', a.name,
             'asset_class', a.asset_class,
             'type', o.type,
             'trade_date', DATE_FORMAT(o.trade_date, '%Y-%m-%d'),
             'settlement_date', DATE_FORMAT(o.settlement_date, '%Y-%m-%d'),
             'quantity', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(o.quantity AS CHAR))),
             'unit_price', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(o.unit_price AS CHAR))),
             'gross_amount', CAST(o.gross_amount AS CHAR),
             'fees', CAST(o.fees AS CHAR),
             'withholding_tax', CAST(o.withholding_tax AS CHAR),
             'notes', o.notes,
             'source', IF(o.import_batch_id IS NULL AND o.source_row_hash IS NULL, 'MANUAL', 'IMPORT'),
             'created_at', DATE_FORMAT(o.created_at, '%Y-%m-%dT%H:%i:%s.000Z')
           ) ORDER BY p.rn), JSON_ARRAY())
      INTO v_items
      FROM tmp_inv_ops_page p
      JOIN investment_operations o ON o.id = p.id
      JOIN assets a ON a.id = o.asset_id
      JOIN accounts ac ON ac.id = o.account_id
     WHERE p.rn <= v_limit;

    DROP TEMPORARY TABLE IF EXISTS tmp_inv_ops_page;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Operações listadas.',
      'data', JSON_OBJECT(
        'items', JSON_EXTRACT(v_items, '$'),
        'next_cursor', JSON_EXTRACT(IF(v_has_more = 1,
          JSON_OBJECT('date', DATE_FORMAT(v_next_date, '%Y-%m-%d'), 'id', v_next_id),
          NULL), '$')
      ),
      'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_operacao_criar$$

-- pbd_id: operacao_criar — só OWNER. A conta precisa ser do espaço, do tipo INVESTMENT e não
-- arquivada. Grava, reprocessa o histórico do ativo e desfaz tudo se alguma saída (inclusive
-- uma venda posterior já existente) ficar sem quantidade.
CREATE PROCEDURE sp_pbd_operacao_criar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_account_id CHAR(36);
  DECLARE v_account_type VARCHAR(20);
  DECLARE v_asset_id CHAR(36);
  DECLARE v_asset_found CHAR(36);
  DECLARE v_type VARCHAR(20);
  DECLARE v_trade_date DATE;
  DECLARE v_settlement_date DATE;
  DECLARE v_quantity DECIMAL(24, 8);
  DECLARE v_unit_price DECIMAL(20, 8);
  DECLARE v_fees DECIMAL(15, 2);
  DECLARE v_withholding DECIMAL(15, 2);
  DECLARE v_notes VARCHAR(255);
  DECLARE v_operation_id CHAR(36);
  DECLARE v_erro VARCHAR(40);
  DECLARE v_erro_asset CHAR(36);
  DECLARE v_operation JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao registrar operação.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_account_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.account_id'));
  SET v_asset_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.asset_id'));
  SET v_type = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.type'));
  SET v_trade_date = STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.trade_date')), '%Y-%m-%d');
  SET v_settlement_date = STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.settlement_date')), '%Y-%m-%d');
  SET v_quantity = CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.quantity')) AS DECIMAL(24, 8));
  SET v_unit_price = CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.unit_price')) AS DECIMAL(20, 8));
  SET v_fees = COALESCE(CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.fees')) AS DECIMAL(15, 2)), 0);
  SET v_withholding = COALESCE(CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.withholding_tax')) AS DECIMAL(15, 2)), 0);
  SET v_notes = NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.notes'))), '');

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);
  SET v_account_type = (
    SELECT ac.type FROM accounts ac
     WHERE ac.id = v_account_id AND ac.space_id = v_space_id AND ac.is_archived = FALSE
     LIMIT 1
  );
  SET v_asset_found = (
    SELECT a.id FROM assets a
     WHERE a.id = v_asset_id AND a.is_active = TRUE AND (a.space_id IS NULL OR a.space_id = v_space_id)
     LIMIT 1
  );

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietário pode registrar operações.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_type IS NULL OR v_type NOT IN ('BUY', 'SELL', 'SUBSCRIPTION', 'TRANSFER_IN', 'TRANSFER_OUT', 'REDEMPTION', 'MATURITY')
      OR v_trade_date IS NULL OR v_quantity IS NULL OR v_quantity <= 0
      OR v_unit_price IS NULL OR v_unit_price < 0 OR v_fees < 0 OR v_withholding < 0 THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS',
      'message', 'Informe tipo, data, quantidade maior que zero e preço (zero ou mais).',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_account_type IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'CONTA_NAO_ENCONTRADA', 'message', 'Conta não encontrada neste espaço.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_account_type <> 'INVESTMENT' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'CONTA_INVALIDA', 'message', 'Operações de investimento precisam de uma conta do tipo Investimento.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_asset_found IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ATIVO_NAO_ENCONTRADO', 'message', 'Ativo não encontrado.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SET v_operation_id = UUID();

    START TRANSACTION;

    INSERT INTO investment_operations (
      id, space_id, account_id, asset_id, type, trade_date, settlement_date, quantity, unit_price,
      gross_amount, fees, withholding_tax, notes, created_by
    ) VALUES (
      v_operation_id, v_space_id, v_account_id, v_asset_id, v_type, v_trade_date, v_settlement_date,
      v_quantity, v_unit_price, ROUND(v_quantity * v_unit_price, 2), v_fees, v_withholding, v_notes, v_user_id
    );

    CALL sp_inv_calcular(v_space_id, v_asset_id, '9999-12-31', v_erro, v_erro_asset);

    IF v_erro IS NOT NULL THEN
      ROLLBACK;
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', v_erro,
        'message', 'Não há quantidade suficiente deste ativo nesta conta para essa saída.',
        'data', JSON_OBJECT('asset_id', v_erro_asset), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      INSERT INTO audit_logs (space_id, actor_user_id, action, entity_type, entity_id, metadata)
      VALUES (v_space_id, v_user_id, 'investment_operation.created', 'investment_operation', v_operation_id,
              JSON_OBJECT('asset_id', v_asset_id, 'type', v_type));
      COMMIT;

      CALL sp_inv_operacao_json(v_operation_id, v_operation);
      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Operação registrada.',
        'data', JSON_OBJECT('operation', JSON_EXTRACT(v_operation, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_operacao_atualizar$$

-- pbd_id: operacao_atualizar — só OWNER. Campos ausentes mantêm o valor atual. `notes` ou
-- `settlement_date` vazios ("") limpam o campo. O ativo não muda — para trocar de ativo, exclua
-- e registre de novo. Reprocessa o histórico e desfaz se ficar quantidade negativa.
CREATE PROCEDURE sp_pbd_operacao_atualizar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_operation_id CHAR(36);
  DECLARE v_found CHAR(36);
  DECLARE v_asset_id CHAR(36);
  DECLARE v_account_id CHAR(36);
  DECLARE v_account_type VARCHAR(20);
  DECLARE v_type VARCHAR(20);
  DECLARE v_trade_date DATE;
  DECLARE v_settlement_date DATE;
  DECLARE v_quantity DECIMAL(24, 8);
  DECLARE v_unit_price DECIMAL(20, 8);
  DECLARE v_fees DECIMAL(15, 2);
  DECLARE v_withholding DECIMAL(15, 2);
  DECLARE v_notes VARCHAR(255);
  DECLARE v_raw_settlement TEXT;
  DECLARE v_raw_notes TEXT;
  DECLARE v_erro VARCHAR(40);
  DECLARE v_erro_asset CHAR(36);
  DECLARE v_operation JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao atualizar operação.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_operation_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.operation_id'));

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);
  SET v_found = (
    SELECT o.id FROM investment_operations o
     WHERE o.id = v_operation_id AND o.space_id = v_space_id AND o.deleted_at IS NULL
     LIMIT 1
  );

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietário pode alterar operações.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_found IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'OPERACAO_NAO_ENCONTRADA', 'message', 'Operação não encontrada.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    -- A linha existe (checado acima), então este SELECT INTO sempre acha resultado.
    SELECT o.asset_id, o.account_id, o.type, o.trade_date, o.settlement_date, o.quantity, o.unit_price,
           o.fees, o.withholding_tax, o.notes
      INTO v_asset_id, v_account_id, v_type, v_trade_date, v_settlement_date, v_quantity, v_unit_price,
           v_fees, v_withholding, v_notes
      FROM investment_operations o
     WHERE o.id = v_operation_id;

    SET v_account_id = COALESCE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.account_id')), v_account_id);
    SET v_type = COALESCE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.type')), v_type);
    SET v_trade_date = COALESCE(STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.trade_date')), '%Y-%m-%d'), v_trade_date);
    SET v_quantity = COALESCE(CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.quantity')) AS DECIMAL(24, 8)), v_quantity);
    SET v_unit_price = COALESCE(CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.unit_price')) AS DECIMAL(20, 8)), v_unit_price);
    SET v_fees = COALESCE(CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.fees')) AS DECIMAL(15, 2)), v_fees);
    SET v_withholding = COALESCE(CAST(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.withholding_tax')) AS DECIMAL(15, 2)), v_withholding);

    SET v_raw_settlement = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.settlement_date'));
    IF v_raw_settlement IS NOT NULL THEN
      SET v_settlement_date = STR_TO_DATE(NULLIF(v_raw_settlement, ''), '%Y-%m-%d');
    END IF;

    SET v_raw_notes = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.notes'));
    IF v_raw_notes IS NOT NULL THEN
      SET v_notes = NULLIF(TRIM(v_raw_notes), '');
    END IF;

    SET v_account_type = (
      SELECT ac.type FROM accounts ac
       WHERE ac.id = v_account_id AND ac.space_id = v_space_id AND ac.is_archived = FALSE
       LIMIT 1
    );

    IF v_type NOT IN ('BUY', 'SELL', 'SUBSCRIPTION', 'TRANSFER_IN', 'TRANSFER_OUT', 'REDEMPTION', 'MATURITY')
        OR v_quantity <= 0 OR v_unit_price < 0 OR v_fees < 0 OR v_withholding < 0 THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'DADOS_INVALIDOS', 'message', 'Revise tipo, quantidade, preço e taxas.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSEIF v_account_type IS NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'CONTA_NAO_ENCONTRADA', 'message', 'Conta não encontrada neste espaço.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSEIF v_account_type <> 'INVESTMENT' THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', 'CONTA_INVALIDA', 'message', 'Operações de investimento precisam de uma conta do tipo Investimento.',
        'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      START TRANSACTION;

      UPDATE investment_operations
         SET account_id = v_account_id,
             type = v_type,
             trade_date = v_trade_date,
             settlement_date = v_settlement_date,
             quantity = v_quantity,
             unit_price = v_unit_price,
             gross_amount = ROUND(v_quantity * v_unit_price, 2),
             fees = v_fees,
             withholding_tax = v_withholding,
             notes = v_notes
       WHERE id = v_operation_id;

      CALL sp_inv_calcular(v_space_id, v_asset_id, '9999-12-31', v_erro, v_erro_asset);

      IF v_erro IS NOT NULL THEN
        ROLLBACK;
        SET p_object_output = JSON_OBJECT(
          'success', FALSE, 'code', v_erro,
          'message', 'Com essa alteração, alguma saída deste ativo ficaria sem quantidade suficiente.',
          'data', JSON_OBJECT('asset_id', v_erro_asset), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      ELSE
        INSERT INTO audit_logs (space_id, actor_user_id, action, entity_type, entity_id, metadata)
        VALUES (v_space_id, v_user_id, 'investment_operation.updated', 'investment_operation', v_operation_id,
                JSON_OBJECT('asset_id', v_asset_id, 'type', v_type));
        COMMIT;

        CALL sp_inv_operacao_json(v_operation_id, v_operation);
        SET p_object_output = JSON_OBJECT(
          'success', TRUE, 'code', 'SUCCESS', 'message', 'Operação atualizada.',
          'data', JSON_OBJECT('operation', JSON_EXTRACT(v_operation, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
        );
      END IF;
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_operacao_excluir$$

-- pbd_id: operacao_excluir — só OWNER. Exclusão lógica. Recusa se uma saída posterior depender
-- desta entrada (QUANTIDADE_INSUFICIENTE).
CREATE PROCEDURE sp_pbd_operacao_excluir(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_operation_id CHAR(36);
  DECLARE v_asset_id CHAR(36);
  DECLARE v_erro VARCHAR(40);
  DECLARE v_erro_asset CHAR(36);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao excluir operação.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_operation_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.operation_id'));

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);
  SET v_asset_id = (
    SELECT o.asset_id FROM investment_operations o
     WHERE o.id = v_operation_id AND o.space_id = v_space_id AND o.deleted_at IS NULL
     LIMIT 1
  );

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietário pode excluir operações.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_asset_id IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'OPERACAO_NAO_ENCONTRADA', 'message', 'Operação não encontrada.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    START TRANSACTION;

    UPDATE investment_operations SET deleted_at = CURRENT_TIMESTAMP(3) WHERE id = v_operation_id;

    CALL sp_inv_calcular(v_space_id, v_asset_id, '9999-12-31', v_erro, v_erro_asset);

    IF v_erro IS NOT NULL THEN
      ROLLBACK;
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', v_erro,
        'message', 'Não é possível excluir: uma saída posterior deste ativo depende desta entrada.',
        'data', JSON_OBJECT('asset_id', v_erro_asset), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      INSERT INTO audit_logs (space_id, actor_user_id, action, entity_type, entity_id, metadata)
      VALUES (v_space_id, v_user_id, 'investment_operation.deleted', 'investment_operation', v_operation_id,
              JSON_OBJECT('asset_id', v_asset_id));
      COMMIT;

      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Operação excluída.',
        'data', JSON_OBJECT('id', v_operation_id), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

-- ---------------------------------------------------------------------------------------------
-- Carteira
-- ---------------------------------------------------------------------------------------------

DROP PROCEDURE IF EXISTS sp_pbd_carteira_posicoes$$

-- pbd_id: carteira_posicoes — membro do espaço. Posições abertas em `date` (o backend manda a
-- data de hoje no fuso do espaço quando o cliente não informa). Filtro opcional asset_class.
-- portfolio_percent é sobre a carteira inteira, mesmo com filtro.
CREATE PROCEDURE sp_pbd_carteira_posicoes(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_date DATE;
  DECLARE v_class VARCHAR(20);
  DECLARE v_erro VARCHAR(40);
  DECLARE v_erro_asset CHAR(36);
  DECLARE v_total DECIMAL(24, 8);
  DECLARE v_positions JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao calcular posições.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_date = COALESCE(STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.date')), '%Y-%m-%d'), CURDATE());
  SET v_class = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.asset_class'));

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);

  IF v_role IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Você não tem acesso a este espaço.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    CALL sp_inv_valorizar(v_space_id, v_date, v_erro, v_erro_asset);

    IF v_erro IS NOT NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', v_erro, 'message', 'O histórico de operações deste ativo está inconsistente.',
        'data', JSON_OBJECT('asset_id', v_erro_asset), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      SET v_total = (SELECT COALESCE(SUM(t.market_value), 0) FROM tmp_inv_pos t WHERE t.quantity > 0);

      SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
               'asset_id', a.id,
               'code', a.code,
               'name', a.name,
               'asset_class', a.asset_class,
               'quantity', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(t.quantity AS CHAR))),
               'average_price', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(ROUND(t.cost / t.quantity, 8) AS CHAR))),
               'cost_basis', CAST(ROUND(t.cost, 2) AS CHAR),
               'last_price', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(t.last_price AS CHAR))),
               'last_price_date', DATE_FORMAT(t.last_price_date, '%Y-%m-%d'),
               'market_value', CAST(ROUND(t.market_value, 2) AS CHAR),
               'unrealized_result', CAST(ROUND(t.market_value - t.cost, 2) AS CHAR),
               'unrealized_percent', IF(t.cost > 0, CAST(ROUND((t.market_value - t.cost) * 100 / t.cost, 2) AS CHAR), NULL),
               'realized_result', CAST(ROUND(t.realized, 2) AS CHAR),
               'portfolio_percent', IF(v_total > 0, CAST(ROUND(t.market_value * 100 / v_total, 2) AS CHAR), '0.00'),
               'price_stale', t.price_stale,
               'accounts', JSON_EXTRACT(COALESCE((
                 SELECT JSON_ARRAYAGG(JSON_OBJECT(
                          'account_id', pc.account_id,
                          'account_name', ac.name,
                          'quantity', TRIM(TRAILING '.' FROM TRIM(TRAILING '0' FROM CAST(pc.quantity AS CHAR)))
                        ) ORDER BY ac.name)
                   FROM tmp_inv_pos_conta pc
                   JOIN accounts ac ON ac.id = pc.account_id
                  WHERE pc.asset_id = t.asset_id AND pc.quantity > 0
               ), JSON_ARRAY()), '$')
             ) ORDER BY t.market_value DESC, a.code), JSON_ARRAY())
        INTO v_positions
        FROM tmp_inv_pos t
        JOIN assets a ON a.id = t.asset_id
       WHERE t.quantity > 0
         AND (v_class IS NULL OR a.asset_class = v_class);

      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Posições calculadas.',
        'data', JSON_OBJECT('date', DATE_FORMAT(v_date, '%Y-%m-%d'), 'positions', JSON_EXTRACT(v_positions, '$')),
        'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_carteira_resumo$$

-- pbd_id: carteira_resumo — membro do espaço. Totais da carteira em `date` e alocação por classe.
-- income_last_12_months soma proventos pagos (fica zero até a fase 3 popular investment_income).
CREATE PROCEDURE sp_pbd_carteira_resumo(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_date DATE;
  DECLARE v_erro VARCHAR(40);
  DECLARE v_erro_asset CHAR(36);
  DECLARE v_market_value DECIMAL(24, 8);
  DECLARE v_cost DECIMAL(24, 8);
  DECLARE v_realized DECIMAL(24, 8);
  DECLARE v_stale TINYINT;
  DECLARE v_count INT;
  DECLARE v_income DECIMAL(15, 2);
  DECLARE v_allocation JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao calcular a carteira.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_date = COALESCE(STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.date')), '%Y-%m-%d'), CURDATE());

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);

  IF v_role IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Você não tem acesso a este espaço.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    CALL sp_inv_valorizar(v_space_id, v_date, v_erro, v_erro_asset);

    IF v_erro IS NOT NULL THEN
      SET p_object_output = JSON_OBJECT(
        'success', FALSE, 'code', v_erro, 'message', 'O histórico de operações deste ativo está inconsistente.',
        'data', JSON_OBJECT('asset_id', v_erro_asset), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    ELSE
      -- Agregado sem GROUP BY sempre devolve uma linha, então este SELECT INTO é seguro.
      SELECT COALESCE(SUM(IF(t.quantity > 0, t.market_value, 0)), 0),
             COALESCE(SUM(IF(t.quantity > 0, t.cost, 0)), 0),
             COALESCE(SUM(t.realized), 0),
             COALESCE(MAX(t.price_stale), 0),
             COALESCE(SUM(IF(t.quantity > 0, 1, 0)), 0)
        INTO v_market_value, v_cost, v_realized, v_stale, v_count
        FROM tmp_inv_pos t;

      SET v_income = (
        SELECT COALESCE(SUM(i.net_amount), 0) FROM investment_income i
         WHERE i.space_id = v_space_id AND i.status = 'PAID' AND i.deleted_at IS NULL
           AND i.payment_date > v_date - INTERVAL 12 MONTH AND i.payment_date <= v_date
      );

      SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
               'asset_class', x.asset_class,
               'market_value', CAST(ROUND(x.mv, 2) AS CHAR),
               'percent', IF(v_market_value > 0, CAST(ROUND(x.mv * 100 / v_market_value, 2) AS CHAR), '0.00')
             ) ORDER BY x.mv DESC), JSON_ARRAY())
        INTO v_allocation
        FROM (
          SELECT a.asset_class, SUM(t.market_value) AS mv
            FROM tmp_inv_pos t
            JOIN assets a ON a.id = t.asset_id
           WHERE t.quantity > 0
           GROUP BY a.asset_class
        ) x;

      SET p_object_output = JSON_OBJECT(
        'success', TRUE, 'code', 'SUCCESS', 'message', 'Carteira calculada.',
        'data', JSON_OBJECT(
          'date', DATE_FORMAT(v_date, '%Y-%m-%d'),
          'market_value', CAST(ROUND(v_market_value, 2) AS CHAR),
          'cost_basis', CAST(ROUND(v_cost, 2) AS CHAR),
          'unrealized_result', CAST(ROUND(v_market_value - v_cost, 2) AS CHAR),
          'unrealized_percent', IF(v_cost > 0, CAST(ROUND((v_market_value - v_cost) * 100 / v_cost, 2) AS CHAR), NULL),
          'realized_result', CAST(ROUND(v_realized, 2) AS CHAR),
          'income_last_12_months', CAST(v_income AS CHAR),
          'positions_count', v_count + 0,
          'price_stale', v_stale + 0,
          'allocation', JSON_EXTRACT(v_allocation, '$')
        ),
        'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
      );
    END IF;
  END IF;
END$$

-- ---------------------------------------------------------------------------------------------
-- Cotações (rotina agendada, sem rota HTTP)
-- ---------------------------------------------------------------------------------------------

DROP PROCEDURE IF EXISTS sp_pbd_cotacoes_ativos_monitorados$$

-- pbd_id: cotacoes_ativos_monitorados — chamada só pelo processo de rotinas (marksfin-jobs),
-- nunca por rota HTTP: devolve códigos de todos os espaços. Ativos globais ativos da fonte
-- pedida que aparecem em alguma operação, com a primeira data de operação (para buscar o
-- histórico) e a data do último preço gravado.
CREATE PROCEDURE sp_pbd_cotacoes_ativos_monitorados(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_source VARCHAR(20);
  DECLARE v_assets JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar ativos monitorados.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_source = COALESCE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.price_source')), 'B3_COTAHIST');

  SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT(
           'asset_id', x.id,
           'code', x.code,
           'first_trade_date', DATE_FORMAT(x.first_trade_date, '%Y-%m-%d'),
           'last_price_date', DATE_FORMAT(x.last_price_date, '%Y-%m-%d')
         ) ORDER BY x.code), JSON_ARRAY())
    INTO v_assets
    FROM (
      SELECT a.id, a.code,
             (SELECT MIN(o.trade_date) FROM investment_operations o
               WHERE o.asset_id = a.id AND o.deleted_at IS NULL) AS first_trade_date,
             (SELECT MAX(ap.price_date) FROM asset_prices ap WHERE ap.asset_id = a.id) AS last_price_date
        FROM assets a
       WHERE a.space_id IS NULL
         AND a.is_active = TRUE
         AND a.price_source = v_source
         AND EXISTS (SELECT 1 FROM investment_operations o WHERE o.asset_id = a.id AND o.deleted_at IS NULL)
    ) x;

  SET p_object_output = JSON_OBJECT(
    'success', TRUE, 'code', 'SUCCESS', 'message', 'Ativos monitorados.',
    'data', JSON_OBJECT('assets', JSON_EXTRACT(v_assets, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
  );
END$$

DROP PROCEDURE IF EXISTS sp_pbd_cotacoes_gravar$$

-- pbd_id: cotacoes_gravar — chamada só pelo processo de rotinas. Recebe
-- `{ price_source, prices: [{ code, date, close }] }` e grava/atualiza o fechamento dos ativos
-- globais daquela fonte. Códigos fora do catálogo são ignorados e contados.
CREATE PROCEDURE sp_pbd_cotacoes_gravar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_source VARCHAR(20);
  DECLARE v_prices JSON;
  DECLARE v_total INT;
  DECLARE v_i INT DEFAULT 0;
  DECLARE v_code VARCHAR(40);
  DECLARE v_date DATE;
  DECLARE v_close DECIMAL(20, 8);
  DECLARE v_asset_id CHAR(36);
  DECLARE v_saved INT DEFAULT 0;
  DECLARE v_ignored INT DEFAULT 0;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao gravar cotações.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_source = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.price_source'));
  SET v_prices = JSON_EXTRACT(p_payload, '$.prices');
  SET v_total = COALESCE(JSON_LENGTH(v_prices), 0);

  IF v_source IS NULL OR v_source NOT IN ('B3_COTAHIST', 'TESOURO', 'CVM') THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_INVALIDOS', 'message', 'Fonte de preço inválida.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    START TRANSACTION;

    WHILE v_i < v_total DO
      SET v_code = UPPER(TRIM(JSON_UNQUOTE(JSON_EXTRACT(v_prices, CONCAT('$[', v_i, '].code')))));
      SET v_date = STR_TO_DATE(JSON_UNQUOTE(JSON_EXTRACT(v_prices, CONCAT('$[', v_i, '].date'))), '%Y-%m-%d');
      SET v_close = CAST(JSON_UNQUOTE(JSON_EXTRACT(v_prices, CONCAT('$[', v_i, '].close'))) AS DECIMAL(20, 8));
      SET v_asset_id = (
        SELECT a.id FROM assets a
         WHERE a.space_id IS NULL AND a.global_flag = 1 AND a.code = v_code AND a.price_source = v_source
         LIMIT 1
      );

      IF v_asset_id IS NULL OR v_date IS NULL OR v_close IS NULL OR v_close <= 0 THEN
        SET v_ignored = v_ignored + 1;
      ELSE
        INSERT INTO asset_prices (asset_id, price_date, close_price, source)
        VALUES (v_asset_id, v_date, v_close, v_source)
        ON DUPLICATE KEY UPDATE close_price = VALUES(close_price), source = VALUES(source);
        SET v_saved = v_saved + 1;
      END IF;

      SET v_i = v_i + 1;
    END WHILE;

    COMMIT;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Cotações gravadas.',
      'data', JSON_OBJECT('saved', v_saved + 0, 'ignored', v_ignored + 0), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

-- ---------------------------------------------------------------------------------------------
-- Corretoras. A tela de contas saiu do app (ADR-008), mas as operações de investimento ficam
-- numa conta do tipo INVESTMENT — a corretora. Estas PBDs só enxergam esse tipo de conta, e
-- nenhuma procedure da planilha ou do dashboard lê `accounts`.
-- ---------------------------------------------------------------------------------------------

DROP PROCEDURE IF EXISTS sp_pbd_corretoras_listar$$

-- pbd_id: corretoras_listar — membro do espaço. Contas INVESTMENT ativas, por nome.
CREATE PROCEDURE sp_pbd_corretoras_listar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_items JSON;
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao listar corretoras.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);

  IF v_role IS NULL THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Você não tem acesso a este espaço.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SET v_items = (
      SELECT COALESCE(JSON_ARRAYAGG(JSON_OBJECT('id', ac.id, 'name', ac.name, 'profile', ac.profile)
                                    ORDER BY ac.name), JSON_ARRAY())
        FROM accounts ac
       WHERE ac.space_id = v_space_id AND ac.type = 'INVESTMENT' AND ac.is_archived = FALSE
    );
    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Corretoras listadas.',
      'data', JSON_OBJECT('items', JSON_EXTRACT(v_items, '$')), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DROP PROCEDURE IF EXISTS sp_pbd_corretora_criar$$

-- pbd_id: corretora_criar — só OWNER. Cria a conta INVESTMENT (saldo inicial zero: o saldo da
-- corretora é a própria carteira). Nome único entre as corretoras ativas do espaço.
CREATE PROCEDURE sp_pbd_corretora_criar(IN p_payload JSON, OUT p_object_output JSON)
BEGIN
  DECLARE v_user_id CHAR(36);
  DECLARE v_space_id CHAR(36);
  DECLARE v_role VARCHAR(10);
  DECLARE v_name VARCHAR(100);
  DECLARE v_profile VARCHAR(2);
  DECLARE v_account_id CHAR(36);
  DECLARE v_error_message TEXT DEFAULT NULL;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_error_message = MESSAGE_TEXT;
    ROLLBACK;
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ERRO_INTERNO', 'message', COALESCE(v_error_message, 'Erro ao cadastrar corretora.'),
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END;

  SET v_user_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.usuario_id'));
  SET v_space_id = JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.space_id'));
  SET v_name = NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.name'))), '');
  SET v_profile = COALESCE(JSON_UNQUOTE(JSON_EXTRACT(p_payload, '$.profile')), 'PF');

  CALL sp_inv_papel(v_space_id, v_user_id, v_role);

  IF v_role IS NULL OR v_role <> 'OWNER' THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'ACESSO_NEGADO', 'message', 'Apenas o proprietário pode cadastrar corretoras.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF v_name IS NULL OR v_profile NOT IN ('PF', 'PJ') THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'DADOS_OBRIGATORIOS', 'message', 'Informe o nome da corretora.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSEIF EXISTS (
    SELECT 1 FROM accounts ac
     WHERE ac.space_id = v_space_id AND ac.type = 'INVESTMENT' AND ac.is_archived = FALSE AND ac.name = v_name
  ) THEN
    SET p_object_output = JSON_OBJECT(
      'success', FALSE, 'code', 'CORRETORA_JA_CADASTRADA', 'message', 'Já existe uma corretora com este nome.',
      'data', JSON_OBJECT(), 'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  ELSE
    SET v_account_id = UUID();
    START TRANSACTION;
    INSERT INTO accounts (id, space_id, name, type, profile, initial_balance, initial_balance_date)
    VALUES (v_account_id, v_space_id, v_name, 'INVESTMENT', v_profile, 0, CURDATE());
    INSERT INTO audit_logs (space_id, actor_user_id, action, entity_type, entity_id, metadata)
    VALUES (v_space_id, v_user_id, 'broker.created', 'account', v_account_id, JSON_OBJECT('name', v_name));
    COMMIT;

    SET p_object_output = JSON_OBJECT(
      'success', TRUE, 'code', 'SUCCESS', 'message', 'Corretora cadastrada.',
      'data', JSON_OBJECT('broker', JSON_OBJECT('id', v_account_id, 'name', v_name, 'profile', v_profile)),
      'errors', JSON_ARRAY(), 'meta', JSON_OBJECT()
    );
  END IF;
END$$

DELIMITER ;

INSERT INTO sys_pbd_ctrl (pbd_id, procedure_alvo, descricao) VALUES
  ('ativos_buscar', 'sp_pbd_ativos_buscar', 'Busca ativos globais e privados do espaco.'),
  ('ativo_cadastrar', 'sp_pbd_ativo_cadastrar', 'Cadastra ativo no catalogo global ou privado do espaco.'),
  ('ativo_preco_manual', 'sp_pbd_ativo_preco_manual', 'Registra preco manual de ativo privado.'),
  ('operacoes_listar', 'sp_pbd_operacoes_listar', 'Lista operacoes de investimento com filtros e cursor.'),
  ('operacao_criar', 'sp_pbd_operacao_criar', 'Registra operacao e valida o historico do ativo.'),
  ('operacao_atualizar', 'sp_pbd_operacao_atualizar', 'Altera operacao e valida o historico do ativo.'),
  ('operacao_excluir', 'sp_pbd_operacao_excluir', 'Exclui logicamente operacao e valida o historico do ativo.'),
  ('carteira_posicoes', 'sp_pbd_carteira_posicoes', 'Posicoes abertas com preco medio e valor de mercado.'),
  ('carteira_resumo', 'sp_pbd_carteira_resumo', 'Totais e alocacao por classe da carteira.'),
  ('cotacoes_ativos_monitorados', 'sp_pbd_cotacoes_ativos_monitorados', 'Ativos globais em carteira, para a rotina de cotacoes.'),
  ('cotacoes_gravar', 'sp_pbd_cotacoes_gravar', 'Grava fechamentos diarios vindos da rotina de cotacoes.'),
  ('corretoras_listar', 'sp_pbd_corretoras_listar', 'Lista as contas INVESTMENT (corretoras) do espaco.'),
  ('corretora_criar', 'sp_pbd_corretora_criar', 'Cadastra corretora (conta INVESTMENT).')
ON DUPLICATE KEY UPDATE procedure_alvo = VALUES(procedure_alvo), descricao = VALUES(descricao);
