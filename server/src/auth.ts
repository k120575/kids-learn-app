// ═══════════ 家長帳號：Google 登入 ＆ Email＋密碼（驗證碼） ═══════════
// 一個 Email＝一個帳號：先 Google 後設密碼、先密碼後連 Google，都會落在同一筆 users。
// session：網頁用 HttpOnly cookie；App（Android）帶 `X-Client: app`，回應 body 另附 token，
//          之後用 `Authorization: Bearer <token>` 呼叫。兩者共用同一張 sessions 表。
// 安全：session token／驗證碼只存 SHA-256 雜湊；密碼 PBKDF2-SHA256；寫入端點驗來源（util.writeAllowed）。

import { codeEmailHtml, sendEmail } from './email.ts'
import { refundState } from './refund.ts'
import {
  EMAIL_RE, b64url, b64urlDecode, bearerToken, clientIp, getCookie, json, maskEmail, nowIso,
  randomToken, readJson, setCookie, sha256Hex, str, throttleClear, throttleHit, timingSafeEq,
  writeAllowed, type Ctx, type D1Db, type Env,
} from './util.ts'

const SESSION_DAYS = 90
const CODE_MINUTES = 10
const CODE_MAX_ATTEMPTS = 5
/** Workers 免費層 CPU 上限下 WebCrypto 原生 PBKDF2 可承受的迭代數（同 overtime-proof 的取捨） */
const PBKDF2_ITERATIONS = 100_000

export interface UserRow {
  id: string; email: string; password_hash: string | null; google_sub: string | null
  name: string | null; is_admin: number; created_at: string; updated_at: string
}

// ───────────────────────── 密碼雜湊 ─────────────────────────

async function pbkdf2(password: string, salt: Uint8Array, iterations: number): Promise<Uint8Array> {
  const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(password), 'PBKDF2', false, ['deriveBits'])
  const bits = await crypto.subtle.deriveBits(
    { name: 'PBKDF2', hash: 'SHA-256', salt: salt as BufferSource, iterations }, key, 256)
  return new Uint8Array(bits)
}

export async function hashPassword(password: string): Promise<string> {
  const salt = new Uint8Array(16)
  crypto.getRandomValues(salt)
  return `pbkdf2$${PBKDF2_ITERATIONS}$${b64url(salt)}$${b64url(await pbkdf2(password, salt, PBKDF2_ITERATIONS))}`
}

export async function verifyPassword(password: string, stored: string): Promise<boolean> {
  const [scheme, iterStr, saltB64, hashB64] = stored.split('$')
  if (scheme !== 'pbkdf2' || !iterStr || !saltB64 || !hashB64) return false
  const hash = await pbkdf2(password, b64urlDecode(saltB64), Number(iterStr))
  return timingSafeEq(b64url(hash), hashB64)
}

// ───────────────────────── session ─────────────────────────

async function createSession(db: D1Db, userId: string): Promise<string> {
  const token = randomToken()
  const now = Date.now()
  await db.prepare('INSERT INTO sessions (token_hash, user_id, created_at, expires_at) VALUES (?, ?, ?, ?)')
    .bind(await sha256Hex(token), userId, new Date(now).toISOString(),
      new Date(now + SESSION_DAYS * 86400_000).toISOString())
    .run()
  return token
}

/** 登入成功的統一回應：一律設 cookie；App 另在 body 拿 token。 */
async function sessionResponse(request: Request, db: D1Db, user: UserRow): Promise<Response> {
  const token = await createSession(db, user.id)
  const isApp = request.headers.get('X-Client') === 'app'
  return json(200, { ok: true, email: user.email, ...(isApp ? { token } : {}) },
    { 'Set-Cookie': setCookie('sid', token, SESSION_DAYS * 86400, request.url) })
}

/** 取出登入中的使用者（Bearer 優先，其次 cookie）；過期 session 順手刪除。 */
export async function currentUser(request: Request, env: Env): Promise<UserRow | null> {
  if (!env.DB) return null
  const token = bearerToken(request) ?? getCookie(request, 'sid')
  if (!token) return null
  const th = await sha256Hex(token)
  const row = await env.DB.prepare(
    'SELECT s.expires_at, u.* FROM sessions s JOIN users u ON u.id = s.user_id WHERE s.token_hash = ?')
    .bind(th).first<UserRow & { expires_at: string }>()
  if (!row) return null
  if (row.expires_at < nowIso()) {
    await env.DB.prepare('DELETE FROM sessions WHERE token_hash = ?').bind(th).run()
    return null
  }
  return row
}

/** 在 VIP 名單內（整個信箱完全相符才算）。登入信箱都驗證過，冒用不了別人的信箱。 */
export function isVip(env: Env, email: string): boolean {
  const list = (env.VIP_EMAILS ?? '').toLowerCase().split(/[\s,;，；、]+/).filter(Boolean)
  return list.includes(email.toLowerCase())
}

/** 有完整版權限：VIP 名單，或有未撤銷的購買紀錄。 */
export async function isEntitled(env: Env, user: UserRow): Promise<boolean> {
  if (isVip(env, user.email)) return true
  const row = await env.DB!.prepare(
    'SELECT 1 AS x FROM entitlements WHERE user_id = ? AND revoked_at IS NULL LIMIT 1').bind(user.id).first()
  return row !== null
}

function noDb(): Response {
  return json(500, { error: '伺服器未綁定 D1 資料庫（wrangler.jsonc d1_databases）' })
}

// ───────────────────────── 帳號建立／連結 ─────────────────────────

async function userByEmail(db: D1Db, email: string): Promise<UserRow | null> {
  return db.prepare('SELECT * FROM users WHERE email = ?').bind(email).first<UserRow>()
}

/** Google 登入：依 sub 找；找不到依 email 連結既有帳號；再沒有就建新帳號。 */
export async function upsertGoogleUser(
  db: D1Db, sub: string, email: string, name: string | null,
): Promise<UserRow> {
  const now = nowIso()
  const bySub = await db.prepare('SELECT * FROM users WHERE google_sub = ?').bind(sub).first<UserRow>()
  if (bySub) return bySub
  const byEmail = await userByEmail(db, email)
  if (byEmail) {
    // Google 的 email 已驗證 → 與同信箱的密碼帳號安全合併
    await db.prepare('UPDATE users SET google_sub = ?, name = COALESCE(name, ?), updated_at = ? WHERE id = ?')
      .bind(sub, name, now, byEmail.id).run()
    return { ...byEmail, google_sub: sub, name: byEmail.name ?? name }
  }
  const id = crypto.randomUUID()
  await db.prepare(
    'INSERT INTO users (id, email, google_sub, name, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)')
    .bind(id, email, sub, name, now, now).run()
  return { id, email, password_hash: null, google_sub: sub, name, is_admin: 0, created_at: now, updated_at: now }
}

// ───────────────────────── Email 驗證碼 ─────────────────────────

function newCode(): string {
  const b = new Uint32Array(1)
  crypto.getRandomValues(b)
  return String(b[0]! % 1_000_000).padStart(6, '0')
}

const codeHash = (email: string, kind: string, code: string) => sha256Hex(`${kind}|${email}|${code}`)

/** 產生並寄出驗證碼。回傳驗證碼本身（僅供 DEV_SHOW_CODE 與測試使用）。 */
async function issueCode(
  env: Env, ctx: Ctx, email: string, kind: 'register' | 'reset', passwordHash: string | null,
): Promise<string> {
  const code = newCode()
  await env.DB!.prepare(
    'INSERT INTO email_codes (email, kind, code_hash, password_hash, attempts, expires_at) VALUES (?, ?, ?, ?, 0, ?) ' +
    'ON CONFLICT(email, kind) DO UPDATE SET code_hash = excluded.code_hash, ' +
    'password_hash = excluded.password_hash, attempts = 0, expires_at = excluded.expires_at')
    .bind(email, kind, await codeHash(email, kind, code), passwordHash,
      new Date(Date.now() + CODE_MINUTES * 60_000).toISOString())
    .run()
  const subject = kind === 'register' ? '寶貝學習樂園｜註冊驗證碼' : '寶貝學習樂園｜重設密碼驗證碼'
  ctx.waitUntil(sendEmail(env, email, subject, codeEmailHtml(code, kind, CODE_MINUTES)))
  return code
}

/** 核對驗證碼。成功即作廢該碼並回傳當初暫存的密碼雜湊（register 用）；失敗回 null。 */
async function consumeCode(
  db: D1Db, email: string, kind: 'register' | 'reset', code: string,
): Promise<{ passwordHash: string | null } | null> {
  const row = await db.prepare('SELECT * FROM email_codes WHERE email = ? AND kind = ?')
    .bind(email, kind).first<{ code_hash: string; password_hash: string | null; attempts: number; expires_at: string }>()
  if (!row) return null
  if (row.expires_at < nowIso() || row.attempts >= CODE_MAX_ATTEMPTS) {
    await db.prepare('DELETE FROM email_codes WHERE email = ? AND kind = ?').bind(email, kind).run()
    return null
  }
  if (!timingSafeEq(row.code_hash, await codeHash(email, kind, code))) {
    await db.prepare('UPDATE email_codes SET attempts = attempts + 1 WHERE email = ? AND kind = ?')
      .bind(email, kind).run()
    return null
  }
  await db.prepare('DELETE FROM email_codes WHERE email = ? AND kind = ?').bind(email, kind).run()
  return { passwordHash: row.password_hash }
}

/** 寄驗證碼的節流：同信箱 10 分鐘 3 封、同 IP 10 分鐘 10 封。 */
async function codeSendAllowed(db: D1Db, email: string, request: Request): Promise<boolean> {
  const byEmail = await throttleHit(db, `code:${email}`, 3, 600)
  const byIp = await throttleHit(db, `code:ip:${clientIp(request)}`, 10, 600)
  return byEmail && byIp
}

const devCode = (env: Env, code: string) => (env.DEV_SHOW_CODE === '1' ? { devCode: code } : {})

// ───────────────────────── Email 註冊／登入／重設 ─────────────────────────

/** POST /api/auth/email/start — { email, password }：寄註冊驗證碼（帳號要等驗證通過才建立） */
export async function handleEmailStart(request: Request, env: Env, ctx: Ctx): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  if (!env.DB) return noDb()
  const body = await readJson(request)
  if (!body) return json(400, { error: '請求格式錯誤' })
  const email = str(body['email']).trim().toLowerCase()
  const password = str(body['password'])
  if (!EMAIL_RE.test(email)) return json(400, { error: '請填入有效的 Email' })
  if (password.length < 8) return json(400, { error: '密碼至少 8 個字元' })

  const existing = await userByEmail(env.DB, email)
  if (existing?.password_hash) {
    return json(409, { error: '這個 Email 已經註冊過，請直接登入，或使用「忘記密碼」' })
  }
  if (!(await codeSendAllowed(env.DB, email, request))) {
    return json(429, { error: '驗證碼寄送太頻繁，請稍後再試' })
  }
  const code = await issueCode(env, ctx, email, 'register', await hashPassword(password))
  return json(200, { ok: true, minutes: CODE_MINUTES, ...devCode(env, code) })
}

/** POST /api/auth/email/verify — { email, code }：驗證碼正確 → 建立（或連結）帳號並登入 */
export async function handleEmailVerify(request: Request, env: Env): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  if (!env.DB) return noDb()
  const body = await readJson(request)
  if (!body) return json(400, { error: '請求格式錯誤' })
  const email = str(body['email']).trim().toLowerCase()
  const code = str(body['code']).trim()
  const hit = await consumeCode(env.DB, email, 'register', code)
  if (!hit?.passwordHash) return json(400, { error: '驗證碼不正確或已過期，請重新取得' })

  const now = nowIso()
  let user = await userByEmail(env.DB, email)
  if (user) {
    // 同信箱已有 Google 帳號：能收到驗證碼＝信箱屬實 → 補上密碼，仍是同一個帳號
    await env.DB.prepare('UPDATE users SET password_hash = ?, updated_at = ? WHERE id = ?')
      .bind(hit.passwordHash, now, user.id).run()
  } else {
    const id = crypto.randomUUID()
    await env.DB.prepare(
      'INSERT INTO users (id, email, password_hash, created_at, updated_at) VALUES (?, ?, ?, ?, ?)')
      .bind(id, email, hit.passwordHash, now, now).run()
    user = {
      id, email, password_hash: hit.passwordHash, google_sub: null, name: null, is_admin: 0,
      created_at: now, updated_at: now,
    }
  }
  return sessionResponse(request, env.DB, user)
}

/** POST /api/auth/login — { email, password } */
export async function handleLogin(request: Request, env: Env): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  if (!env.DB) return noDb()
  const body = await readJson(request)
  if (!body) return json(400, { error: '請求格式錯誤' })
  const email = str(body['email']).trim().toLowerCase()
  const password = str(body['password'])

  // 節流擋在查帳號／跑 PBKDF2 之前：同信箱 15 分鐘 10 次、同 IP 15 分鐘 30 次
  const okEmail = await throttleHit(env.DB, `login:${email}`, 10, 900)
  const okIp = await throttleHit(env.DB, `login:ip:${clientIp(request)}`, 30, 900)
  if (!okEmail || !okIp) return json(429, { error: '嘗試次數過多，請 15 分鐘後再試' })

  const user = await userByEmail(env.DB, email)
  // 帳號不存在與密碼錯誤回同一訊息（防枚舉）
  if (!user) return json(401, { error: 'Email 或密碼不正確' })
  if (!user.password_hash) {
    return json(401, { error: '這個帳號是用 Google 註冊的，請改用「使用 Google 帳號繼續」' })
  }
  if (!(await verifyPassword(password, user.password_hash))) {
    return json(401, { error: 'Email 或密碼不正確' })
  }
  await throttleClear(env.DB, `login:${email}`)
  return sessionResponse(request, env.DB, user)
}

/** POST /api/auth/forgot — { email }：寄重設密碼驗證碼。一律回 200（防枚舉） */
export async function handleForgot(request: Request, env: Env, ctx: Ctx): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  if (!env.DB) return noDb()
  const body = await readJson(request)
  if (!body) return json(400, { error: '請求格式錯誤' })
  const email = str(body['email']).trim().toLowerCase()
  if (!EMAIL_RE.test(email)) return json(400, { error: '請填入有效的 Email' })
  let code = ''
  if (await codeSendAllowed(env.DB, email, request)) {
    // 帳號存在才真的寄；回應內容與不存在時一字不差
    if (await userByEmail(env.DB, email)) code = await issueCode(env, ctx, email, 'reset', null)
  }
  return json(200, {
    ok: true, minutes: CODE_MINUTES,
    message: '若該 Email 有帳號，驗證碼已寄出',
    ...(code ? devCode(env, code) : {}),
  })
}

/** POST /api/auth/reset — { email, code, password }：重設密碼並登入，舊 session 全部失效 */
export async function handleReset(request: Request, env: Env): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  if (!env.DB) return noDb()
  const body = await readJson(request)
  if (!body) return json(400, { error: '請求格式錯誤' })
  const email = str(body['email']).trim().toLowerCase()
  const code = str(body['code']).trim()
  const password = str(body['password'])
  if (password.length < 8) return json(400, { error: '密碼至少 8 個字元' })
  const user = await userByEmail(env.DB, email)
  if (!user || !(await consumeCode(env.DB, email, 'reset', code))) {
    return json(400, { error: '驗證碼不正確或已過期，請重新取得' })
  }
  const passwordHash = await hashPassword(password)
  // 改密碼＝撤銷該帳號在外的一切登入（帳號被盜時改密碼才趕得走人）
  await env.DB.batch([
    env.DB.prepare('UPDATE users SET password_hash = ?, updated_at = ? WHERE id = ?')
      .bind(passwordHash, nowIso(), user.id),
    env.DB.prepare('DELETE FROM sessions WHERE user_id = ?').bind(user.id),
  ])
  await throttleClear(env.DB, `login:${email}`)
  return sessionResponse(request, env.DB, { ...user, password_hash: passwordHash })
}

/** POST /api/auth/logout */
export async function handleLogout(request: Request, env: Env): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  const token = bearerToken(request) ?? getCookie(request, 'sid')
  if (token && env.DB) {
    await env.DB.prepare('DELETE FROM sessions WHERE token_hash = ?').bind(await sha256Hex(token)).run()
  }
  return json(200, { ok: true }, { 'Set-Cookie': setCookie('sid', '', 0, request.url) })
}

/** GET /api/me — 登入狀態＋是否已解鎖完整版 */
export async function handleMe(request: Request, env: Env): Promise<Response> {
  if (!env.DB) return noDb()
  const user = await currentUser(request, env)
  if (!user) return json(200, { user: null, entitled: false })
  return json(200, {
    user: {
      email: user.email, name: user.name ?? '',
      hasPassword: user.password_hash !== null, hasGoogle: user.google_sub !== null,
      isAdmin: user.is_admin === 1,
    },
    entitled: await isEntitled(env, user),
    refund: await refundState(env, user),
  })
}

/**
 * POST /api/account/delete — 刪除帳號與其所有資料（進度、解鎖權益、登入狀態）。
 * 訂單列保留供對帳，但解除與帳號的關聯（user_id 設 NULL）。此動作無法復原。
 */
export async function handleAccountDelete(request: Request, env: Env): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  if (!env.DB) return noDb()
  const user = await currentUser(request, env)
  if (!user) return json(401, { error: '請先登入' })
  await env.DB.batch([
    env.DB.prepare('DELETE FROM sessions WHERE user_id = ?').bind(user.id),
    env.DB.prepare('DELETE FROM progress WHERE user_id = ?').bind(user.id),
    env.DB.prepare('DELETE FROM entitlements WHERE user_id = ?').bind(user.id),
    env.DB.prepare('DELETE FROM email_codes WHERE email = ?').bind(user.email),
    env.DB.prepare('UPDATE orders SET user_id = NULL WHERE user_id = ?').bind(user.id),
    env.DB.prepare('DELETE FROM users WHERE id = ?').bind(user.id),
  ])
  console.log('[account] 帳號已刪除', { email: maskEmail(user.email) })
  return json(200, { ok: true }, { 'Set-Cookie': setCookie('sid', '', 0, request.url) })
}

// ───────────────────────── Google：網頁（授權碼流程） ─────────────────────────

interface GoogleClaims {
  sub?: string; email?: string; email_verified?: boolean | string; name?: string
  iss?: string; aud?: string; exp?: number
}

/** 解出 id_token 的 payload（不驗簽——只用在「直接向 Google token 端點換來」的情境） */
function decodeJwtPayload(idToken: string): GoogleClaims | null {
  try {
    const payload = idToken.split('.')[1]!
    return JSON.parse(new TextDecoder().decode(b64urlDecode(payload))) as GoogleClaims
  } catch {
    return null
  }
}

/** GET /api/auth/google — 導去 Google 同意畫面（state 防 CSRF，存 cookie 比對） */
export async function handleGoogleStart(request: Request, env: Env): Promise<Response> {
  if (!env.GOOGLE_CLIENT_ID || !env.GOOGLE_CLIENT_SECRET) {
    return json(500, { error: '伺服器未設定 Google 登入參數（GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET）' })
  }
  const state = randomToken()
  const q = new URLSearchParams({
    client_id: env.GOOGLE_CLIENT_ID,
    redirect_uri: `${new URL(request.url).origin}/api/auth/google/callback`,
    response_type: 'code',
    scope: 'openid email profile',
    state,
    prompt: 'select_account',
  })
  return new Response(null, {
    status: 302,
    headers: {
      Location: `https://accounts.google.com/o/oauth2/v2/auth?${q}`,
      'Set-Cookie': setCookie('oauth_state', state, 600, request.url),
    },
  })
}

/** GET /api/auth/google/callback — 換 token、建/連結帳號、開 session、302 回首頁 */
export async function handleGoogleCallback(request: Request, env: Env): Promise<Response> {
  const fail = (q: string) => new Response(null, { status: 302, headers: { Location: `/?autherr=${q}` } })
  if (!env.DB || !env.GOOGLE_CLIENT_ID || !env.GOOGLE_CLIENT_SECRET) return fail('config')

  const url = new URL(request.url)
  const code = url.searchParams.get('code')
  const state = url.searchParams.get('state')
  const cookieState = getCookie(request, 'oauth_state')
  if (!code || !state || !cookieState || state !== cookieState) return fail('state')

  const tokenRes = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      code,
      client_id: env.GOOGLE_CLIENT_ID,
      client_secret: env.GOOGLE_CLIENT_SECRET,
      redirect_uri: `${url.origin}/api/auth/google/callback`,
      grant_type: 'authorization_code',
    }),
  })
  if (!tokenRes.ok) {
    // 只記 Google 回的錯誤代碼（invalid_client＝secret 不對；invalid_grant＝code 過期/重複使用），不記任何機密
    const err = await tokenRes.json().catch(() => null) as { error?: string } | null
    console.error('[auth] Google token 交換失敗', { status: tokenRes.status, error: err?.error })
    return fail('token')
  }
  const tokenData = await tokenRes.json() as { id_token?: string }
  // id_token 是直接向 Google token 端點（TLS）換得，依官方指引可直接解 payload 不必驗簽
  const claims = tokenData.id_token ? decodeJwtPayload(tokenData.id_token) : null
  if (!claims?.sub || !claims.email) return fail('claims')

  const user = await upsertGoogleUser(env.DB, claims.sub, claims.email.trim().toLowerCase(), claims.name ?? null)
  const token = await createSession(env.DB, user.id)
  const headers = new Headers({ Location: '/?login=1' })
  headers.append('Set-Cookie', setCookie('sid', token, SESSION_DAYS * 86400, request.url))
  headers.append('Set-Cookie', setCookie('oauth_state', '', 0, request.url))
  return new Response(null, { status: 302, headers })
}

// ───────────────────────── Google：App（ID token） ─────────────────────────

interface Jwk { kid: string; kty: string; n: string; e: string; alg?: string }
let jwksCache: { keys: Jwk[]; at: number } | null = null

async function googleJwks(): Promise<Jwk[]> {
  if (jwksCache && Date.now() - jwksCache.at < 3600_000) return jwksCache.keys
  const res = await fetch('https://www.googleapis.com/oauth2/v3/certs')
  if (!res.ok) throw new Error(`jwks ${res.status}`)
  const data = await res.json() as { keys: Jwk[] }
  jwksCache = { keys: data.keys, at: Date.now() }
  return data.keys
}

/** 測試用：清掉金鑰快取 */
export function resetJwksCacheForTest(): void { jwksCache = null }

/**
 * 驗證 App 送來的 Google ID token（RS256 簽章、發行者、對象、效期）。
 * 這顆 token 是經過使用者裝置轉手來的，不像網頁流程是伺服器直接向 Google 換的，所以必須驗簽。
 */
export async function verifyGoogleIdToken(idToken: string, clientId: string): Promise<GoogleClaims | null> {
  const parts = idToken.split('.')
  if (parts.length !== 3) return null
  let header: { kid?: string; alg?: string }
  try {
    header = JSON.parse(new TextDecoder().decode(b64urlDecode(parts[0]!))) as typeof header
  } catch {
    return null
  }
  if (header.alg !== 'RS256' || !header.kid) return null
  let jwk = (await googleJwks()).find(k => k.kid === header.kid)
  if (!jwk) {
    // Google 會輪替金鑰：快取裡找不到就重抓一次
    jwksCache = null
    jwk = (await googleJwks()).find(k => k.kid === header.kid)
    if (!jwk) return null
  }
  const key = await crypto.subtle.importKey(
    'jwk', { kty: jwk.kty, n: jwk.n, e: jwk.e, alg: 'RS256', ext: true },
    { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['verify'])
  const ok = await crypto.subtle.verify(
    'RSASSA-PKCS1-v1_5', key, b64urlDecode(parts[2]!) as BufferSource,
    new TextEncoder().encode(`${parts[0]}.${parts[1]}`))
  if (!ok) return null
  const claims = decodeJwtPayload(idToken)
  if (!claims) return null
  if (claims.iss !== 'accounts.google.com' && claims.iss !== 'https://accounts.google.com') return null
  if (claims.aud !== clientId) return null
  if (!claims.exp || claims.exp * 1000 < Date.now()) return null
  if (claims.email_verified !== true && claims.email_verified !== 'true') return null
  if (!claims.sub || !claims.email) return null
  return claims
}

/** POST /api/auth/google/idtoken — { idToken }：App 用 Google 登入後換本站 session */
export async function handleGoogleIdToken(request: Request, env: Env): Promise<Response> {
  // 只收 App 的請求：自訂標頭會觸發瀏覽器的跨站預檢（本站不回 CORS），
  // 外站頁面因此無法代送這個請求來把受害者「登入成攻擊者的帳號」。
  if (request.headers.get('X-Client') !== 'app' && !writeAllowed(request)) {
    return json(403, { error: '僅接受 App 或本站頁面的請求' })
  }
  if (!env.DB) return noDb()
  if (!env.GOOGLE_CLIENT_ID) return json(500, { error: '伺服器未設定 GOOGLE_CLIENT_ID' })
  const body = await readJson(request)
  const idToken = body ? str(body['idToken']) : ''
  if (!idToken) return json(400, { error: '缺少 idToken' })
  let claims: GoogleClaims | null
  try {
    claims = await verifyGoogleIdToken(idToken, env.GOOGLE_CLIENT_ID)
  } catch (err) {
    console.error('[auth] 取得 Google 公鑰失敗', { error: String(err) })
    return json(503, { error: '暫時無法驗證 Google 登入，請稍後再試' })
  }
  if (!claims) return json(401, { error: 'Google 登入驗證失敗' })
  const user = await upsertGoogleUser(env.DB, claims.sub!, claims.email!.trim().toLowerCase(), claims.name ?? null)
  return sessionResponse(request, env.DB, user)
}
