// ═══════════ 共用型別與小工具 ═══════════

// ── Cloudflare D1 最小結構型別（避免引入 workers-types；真 D1Database 結構相容） ──
export interface D1Stmt {
  bind(...values: unknown[]): D1Stmt
  first<T = Record<string, unknown>>(): Promise<T | null>
  run(): Promise<unknown>
  all<T = Record<string, unknown>>(): Promise<{ results: T[] }>
}
export interface D1Db {
  prepare(sql: string): D1Stmt
  /** 一批語句在單一交易內執行（全成功或全不動） */
  batch(statements: D1Stmt[]): Promise<unknown>
}

export interface Ctx { waitUntil(p: Promise<unknown>): void }
export const NOOP_CTX: Ctx = { waitUntil: () => {} }

export interface Env {
  DB?: D1Db
  /** 靜態檔（Flutter 網頁版），wrangler.jsonc assets.binding */
  ASSETS?: { fetch(request: Request): Promise<Response> }
  // Google 登入
  GOOGLE_CLIENT_ID?: string
  GOOGLE_CLIENT_SECRET?: string
  // 寄信（Resend）
  RESEND_API_KEY?: string
  MAIL_FROM?: string
  /** '1'＝API 直接回傳驗證碼（只給本地開發用，正式環境不可設） */
  DEV_SHOW_CODE?: string
  // 綠界
  ECPAY_MERCHANT_ID?: string
  ECPAY_HASH_KEY?: string
  ECPAY_HASH_IV?: string
  /** 'prod' 打正式環境；未設／其他值一律打測試環境 */
  ECPAY_ENV?: string
  /** 商家檢查碼（廠商後台 → 信用卡收單 → 信用卡授權資訊），退款前查詢交易狀態要用 */
  ECPAY_CREDIT_CHECK_CODE?: string
  /**
   * VIP 信箱：登入後直接視為已購買完整版。多個用逗號、分號、空白或換行分隔，不分大小寫。
   * 在 CF 後台設定，不可寫進程式碼或 wrangler.jsonc（repo 是公開的）。
   */
  VIP_EMAILS?: string
  // Google Play 購買驗證
  PLAY_PACKAGE_NAME?: string
  PLAY_SERVICE_ACCOUNT_JSON?: string
}

export function json(status: number, body: unknown, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', ...headers },
  })
}

export const nowIso = (): string => new Date().toISOString()

export const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/

export function b64url(bytes: Uint8Array): string {
  let s = ''
  for (const b of bytes) s += String.fromCharCode(b)
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

export function b64urlDecode(s: string): Uint8Array {
  const bin = atob(s.replace(/-/g, '+').replace(/_/g, '/'))
  return Uint8Array.from(bin, c => c.charCodeAt(0))
}

export function randomToken(): string {
  const b = new Uint8Array(32)
  crypto.getRandomValues(b)
  return b64url(b)
}

export async function sha256Hex(s: string): Promise<string> {
  const d = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s))
  return [...new Uint8Array(d)].map(b => b.toString(16).padStart(2, '0')).join('')
}

/** 常數時間比較（避免逐字元早退的 timing 差異） */
export function timingSafeEq(a: string, b: string): boolean {
  if (a.length !== b.length) return false
  let diff = 0
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i)
  return diff === 0
}

/** 讀 JSON body；格式錯誤回 null */
export async function readJson(request: Request): Promise<Record<string, unknown> | null> {
  try {
    const v = await request.json() as unknown
    return v && typeof v === 'object' && !Array.isArray(v) ? v as Record<string, unknown> : null
  } catch {
    return null
  }
}

export const str = (v: unknown): string => (typeof v === 'string' ? v : '')

/**
 * 寫入類端點的來源檢查（防 CSRF）：
 * - App（Android）用 `Authorization: Bearer` 帶 session，不靠 cookie，瀏覽器的跨站請求偽造打不到 → 放行。
 * - 網頁靠 cookie：瀏覽器對同源 POST 一定帶 Origin，必須與本站同源。
 */
export function writeAllowed(request: Request): boolean {
  if (bearerToken(request)) return true
  const origin = request.headers.get('Origin')
  if (!origin) return false
  try {
    const o = new URL(origin)
    if (o.hostname === 'localhost' || o.hostname === '127.0.0.1') return true
    return o.host === new URL(request.url).host
  } catch {
    return false
  }
}

export function bearerToken(request: Request): string | null {
  const h = request.headers.get('Authorization')
  return h && h.startsWith('Bearer ') && h.length > 7 ? h.slice(7) : null
}

export function getCookie(request: Request, name: string): string | null {
  const raw = request.headers.get('Cookie')
  if (!raw) return null
  for (const part of raw.split(';')) {
    const [k, ...v] = part.trim().split('=')
    if (k === name) return v.join('=')
  }
  return null
}

export function setCookie(name: string, value: string, maxAgeSec: number, requestUrl: string): string {
  const secure = new URL(requestUrl).protocol === 'https:' ? '; Secure' : ''
  return `${name}=${value}; Path=/; Max-Age=${maxAgeSec}; HttpOnly; SameSite=Lax${secure}`
}

export function clientIp(request: Request): string {
  return request.headers.get('CF-Connecting-IP') ?? 'unknown'
}

/**
 * 固定視窗節流：同一個 key 在 windowSec 內最多 limit 次。回傳這次是否放行（放行即計數）。
 */
export async function throttleHit(db: D1Db, key: string, limit: number, windowSec: number): Promise<boolean> {
  const now = Math.floor(Date.now() / 1000)
  const row = await db.prepare('SELECT count, window_start FROM throttle WHERE key = ?')
    .bind(key).first<{ count: number; window_start: number }>()
  if (!row || now - row.window_start >= windowSec) {
    await db.prepare(
      'INSERT INTO throttle (key, count, window_start) VALUES (?, 1, ?) ' +
      'ON CONFLICT(key) DO UPDATE SET count = 1, window_start = excluded.window_start')
      .bind(key, now).run()
    return true
  }
  if (row.count >= limit) return false
  await db.prepare('UPDATE throttle SET count = count + 1 WHERE key = ?').bind(key).run()
  return true
}

export async function throttleClear(db: D1Db, key: string): Promise<void> {
  await db.prepare('DELETE FROM throttle WHERE key = ?').bind(key).run()
}

/** log 用遮蔽：只留首字與網域，不把完整信箱寫進 Workers Logs */
export function maskEmail(addr: string): string {
  const at = addr.indexOf('@')
  return at <= 0 ? '***' : `${addr[0]}***${addr.slice(at)}`
}
