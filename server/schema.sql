-- ═══════════ 寶貝學習樂園 後端 D1 schema ═══════════
-- 本地  npx wrangler d1 execute kids-learn --local  --file schema.sql
-- 正式  npx wrangler d1 execute kids-learn --remote --file schema.sql
-- 全部 IF NOT EXISTS：重跑安全（之後的欄位變更另立 migrations/ 檔）。

-- 家長帳號。一個 email＝一個帳號（Google 與密碼登入共用）。
CREATE TABLE IF NOT EXISTS users (
  id            TEXT PRIMARY KEY,             -- uuid
  email         TEXT NOT NULL UNIQUE,         -- 一律小寫
  password_hash TEXT,                         -- pbkdf2$iter$saltB64$hashB64；NULL＝沒設密碼（僅 Google）
  google_sub    TEXT UNIQUE,                  -- Google 帳號永久識別碼；NULL＝沒連 Google
  name          TEXT,
  is_admin      INTEGER NOT NULL DEFAULT 0,   -- 管理頁旗標；只能手動下 SQL 設，程式端無提權路徑
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sessions (
  token_hash TEXT PRIMARY KEY,                -- SHA-256(session token)：DB 外洩不等於 session 外洩
  user_id    TEXT NOT NULL,
  created_at TEXT NOT NULL,
  expires_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_sessions_user ON sessions(user_id);

-- Email 驗證碼（註冊／重設密碼各一筆，重寄即覆蓋）。只存雜湊。
CREATE TABLE IF NOT EXISTS email_codes (
  email         TEXT NOT NULL,
  kind          TEXT NOT NULL,                -- 'register' | 'reset'
  code_hash     TEXT NOT NULL,
  password_hash TEXT,                         -- 註冊時先存好的密碼雜湊，驗證通過才寫進 users
  attempts      INTEGER NOT NULL DEFAULT 0,   -- 輸錯次數，達上限即作廢
  expires_at    TEXT NOT NULL,
  PRIMARY KEY (email, kind)
);

-- 節流計數（登入失敗、寄驗證碼）。key 例：'login:a@b.c'、'code:ip:1.2.3.4'
CREATE TABLE IF NOT EXISTS throttle (
  key          TEXT PRIMARY KEY,
  count        INTEGER NOT NULL,
  window_start INTEGER NOT NULL               -- epoch 秒
);

-- 綠界訂單（一次性買斷）。帳號刪除後 user_id 設 NULL，訂單列保留供對帳。
CREATE TABLE IF NOT EXISTS orders (
  trade_no       TEXT PRIMARY KEY,            -- MerchantTradeNo
  user_id        TEXT,
  amount         INTEGER NOT NULL,
  status         TEXT NOT NULL,               -- pending | paid | refund_requested（家長已申請、待退刷）| refunded
  ecpay_trade_no TEXT,
  gwsr           TEXT,                        -- 信用卡授權單號（退款查詢要用）
  payment_type   TEXT,
  rtn_code       TEXT,
  rtn_msg        TEXT,
  simulate_paid  INTEGER NOT NULL DEFAULT 0,
  paid_at        TEXT,
  refunded_at    TEXT,
  created_at     TEXT NOT NULL,
  updated_at     TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_orders_user ON orders(user_id);

-- 解鎖權益。source＝'ecpay'（網頁買）或 'play'（Google Play 買）；ref＝訂單編號或購買憑證雜湊。
-- 同一筆購買只能掛在一個帳號（UNIQUE(source, ref)），避免一份 Play 購買被多個帳號認領。
CREATE TABLE IF NOT EXISTS entitlements (
  user_id    TEXT NOT NULL,
  source     TEXT NOT NULL,
  ref        TEXT NOT NULL,
  granted_at TEXT NOT NULL,
  revoked_at TEXT,
  PRIMARY KEY (user_id, source),
  UNIQUE (source, ref)
);

-- 遊戲進度快照（整包 JSON，合併邏輯在 App 端；伺服器只存最新一份）。
CREATE TABLE IF NOT EXISTS progress (
  user_id    TEXT PRIMARY KEY,
  snapshot   TEXT NOT NULL,
  updated_at TEXT NOT NULL
);

-- 管理操作紀錄（退款、撤銷）。
CREATE TABLE IF NOT EXISTS admin_audit (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  admin_id   TEXT NOT NULL,
  action     TEXT NOT NULL,
  target     TEXT NOT NULL,
  detail     TEXT,
  created_at TEXT NOT NULL
);
