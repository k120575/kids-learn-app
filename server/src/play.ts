// ═══════════ Google Play 購買認領：把 App 內買斷掛到帳號上 ═══════════
// App 在 Play 買完（或還原購買）後，把購買憑證送來；伺服器向 Google Play Developer API 驗證，
// 通過就在帳號上記一筆解鎖權益 → 同一個帳號登入網頁版也解鎖。
//
// API（2026-12-03 查證官方文件）：purchases.products.get
//   GET https://androidpublisher.googleapis.com/androidpublisher/v3/applications/{packageName}/purchases/products/{productId}/tokens/{token}
//   scope: https://www.googleapis.com/auth/androidpublisher；purchaseState 0＝已購買、1＝已取消、2＝待處理
// 驗證身分用服務帳戶（PLAY_SERVICE_ACCOUNT_JSON）；未設定時此端點回 503，App 端維持只信任 Play 本機結果。

import { currentUser } from './auth.ts'
import { b64url, json, nowIso, readJson, sha256Hex, str, writeAllowed, type Env } from './util.ts'

/** 可認領的商品（與 App 的 kFullUnlockSku 一致） */
const FULL_UNLOCK_SKU = 'full_unlock_family'

interface ServiceAccount { client_email: string; private_key: string; token_uri?: string }

let tokenCache: { token: string; exp: number } | null = null
export function resetPlayTokenCacheForTest(): void { tokenCache = null }

function pemToDer(pem: string): Uint8Array {
  const b64 = pem.replace(/-----[^-]+-----/g, '').replace(/\s+/g, '')
  return Uint8Array.from(atob(b64), c => c.charCodeAt(0))
}

/** 用服務帳戶私鑰簽 JWT，向 Google 換 access token（快取到過期前 1 分鐘） */
async function accessToken(sa: ServiceAccount): Promise<string> {
  const now = Math.floor(Date.now() / 1000)
  if (tokenCache && tokenCache.exp - 60 > now) return tokenCache.token
  const tokenUri = sa.token_uri ?? 'https://oauth2.googleapis.com/token'
  const enc = (o: unknown) => b64url(new TextEncoder().encode(JSON.stringify(o)))
  const unsigned = `${enc({ alg: 'RS256', typ: 'JWT' })}.${enc({
    iss: sa.client_email, scope: 'https://www.googleapis.com/auth/androidpublisher',
    aud: tokenUri, iat: now, exp: now + 3600,
  })}`
  const key = await crypto.subtle.importKey(
    'pkcs8', pemToDer(sa.private_key) as BufferSource,
    { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['sign'])
  const sig = await crypto.subtle.sign('RSASSA-PKCS1-v1_5', key, new TextEncoder().encode(unsigned))
  const res = await fetch(tokenUri, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
      assertion: `${unsigned}.${b64url(new Uint8Array(sig))}`,
    }),
  })
  if (!res.ok) throw new Error(`google token ${res.status}: ${(await res.text()).slice(0, 200)}`)
  const data = await res.json() as { access_token: string; expires_in: number }
  tokenCache = { token: data.access_token, exp: now + data.expires_in }
  return data.access_token
}

/**
 * POST /api/play/claim — { productId, purchaseToken }（需登入）
 * 回 { entitled }：true＝Play 確認已購買並已掛到帳號；false＝Play 說未購買/已取消（已掛的權益一併撤銷）。
 */
export async function handlePlayClaim(request: Request, env: Env): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受 App 的請求' })
  if (!env.DB) return json(500, { error: '伺服器未綁定 D1 資料庫' })
  const user = await currentUser(request, env)
  if (!user) return json(401, { error: '請先登入' })
  const body = await readJson(request)
  const productId = body ? str(body['productId']) : ''
  const purchaseToken = body ? str(body['purchaseToken']) : ''
  if (productId !== FULL_UNLOCK_SKU || !purchaseToken) return json(400, { error: '參數不正確' })
  if (!env.PLAY_SERVICE_ACCOUNT_JSON || !env.PLAY_PACKAGE_NAME) {
    return json(503, { error: '伺服器尚未設定 Google Play 購買驗證' })
  }

  let state: number | undefined
  try {
    const sa = JSON.parse(env.PLAY_SERVICE_ACCOUNT_JSON) as ServiceAccount
    const res = await fetch(
      'https://androidpublisher.googleapis.com/androidpublisher/v3/applications/' +
      `${encodeURIComponent(env.PLAY_PACKAGE_NAME)}/purchases/products/${encodeURIComponent(productId)}` +
      `/tokens/${encodeURIComponent(purchaseToken)}`,
      { headers: { Authorization: `Bearer ${await accessToken(sa)}` } })
    if (res.status === 400 || res.status === 404 || res.status === 410) {
      // 憑證無效／不存在／已失效：不解鎖，但也不動既有權益（這不是 Play 對「已取消」的明確答覆）
      return json(200, { entitled: false })
    } else if (!res.ok) {
      throw new Error(`play api ${res.status}: ${(await res.text()).slice(0, 200)}`)
    } else {
      state = (await res.json() as { purchaseState?: number }).purchaseState
    }
  } catch (err) {
    console.error('[play] 購買驗證失敗', { error: String(err) })
    return json(502, { error: '暫時無法向 Google Play 驗證購買，請稍後再試' })
  }

  const ref = await sha256Hex(purchaseToken)
  const now = nowIso()
  if (state !== 0) {
    // 已取消（退款）或待處理：撤銷這張憑證掛過的權益
    await env.DB.prepare(
      'UPDATE entitlements SET revoked_at = ? WHERE source = ? AND ref = ? AND revoked_at IS NULL')
      .bind(now, 'play', ref).run()
    return json(200, { entitled: false, pending: state === 2 })
  }
  // 同一張購買憑證只能掛在一個帳號
  const owner = await env.DB.prepare('SELECT user_id FROM entitlements WHERE source = ? AND ref = ?')
    .bind('play', ref).first<{ user_id: string }>()
  if (owner && owner.user_id !== user.id) {
    return json(409, { error: '這筆 Google Play 購買已經綁定到另一個帳號' })
  }
  await env.DB.prepare(
    'INSERT INTO entitlements (user_id, source, ref, granted_at, revoked_at) VALUES (?, ?, ?, ?, NULL) ' +
    'ON CONFLICT(user_id, source) DO UPDATE SET ref = excluded.ref, granted_at = excluded.granted_at, revoked_at = NULL')
    .bind(user.id, 'play', ref, now).run()
  return json(200, { entitled: true })
}
