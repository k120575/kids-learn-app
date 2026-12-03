import assert from 'node:assert/strict'
import { afterEach, describe, it } from 'node:test'

import { resetPlayTokenCacheForTest } from '../src/play.ts'
import type { Env } from '../src/util.ts'
import { call, makeEnv, mockFetch, registerEmail } from './helpers.ts'

let restore: (() => void) | null = null
afterEach(() => { restore?.(); restore = null; resetPlayTokenCacheForTest() })

describe('進度同步', () => {
  it('未登入 401；尚無資料回 null；存了讀得回來；可刪除', async () => {
    const env = makeEnv()
    assert.equal((await call(env, '/api/progress')).status, 401)
    const sid = await registerEmail(env, 'a@b.co')
    assert.deepEqual(await (await call(env, '/api/progress', { cookie: sid })).json(), { snapshot: null })

    const snap = { schema: 1, deviceId: 'd1', updatedAt: 123, profiles: [{ id: 'default', name: '寶貝' }], data: {} }
    assert.equal((await call(env, '/api/progress', { method: 'PUT', json: { snapshot: snap }, cookie: sid })).status, 200)
    const got = await (await call(env, '/api/progress', { cookie: sid })).json() as { snapshot: unknown }
    assert.deepEqual(got.snapshot, snap)

    assert.equal((await call(env, '/api/progress', { method: 'DELETE', cookie: sid })).status, 200)
    assert.deepEqual(await (await call(env, '/api/progress', { cookie: sid })).json(), { snapshot: null })
  })

  it('每個帳號各自一份，互不可見', async () => {
    const env = makeEnv()
    const a = await registerEmail(env, 'a@b.co')
    const b = await registerEmail(env, 'b@b.co')
    await call(env, '/api/progress', { method: 'PUT', json: { snapshot: { who: 'a' } }, cookie: a })
    assert.deepEqual(await (await call(env, '/api/progress', { cookie: b })).json(), { snapshot: null })
  })

  it('App（Bearer）與網頁（cookie）登入同一帳號 → 讀寫同一份進度', async () => {
    const env = makeEnv()
    const web = await registerEmail(env, 'a@b.co', 'password123')
    const login = await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'password123' }, app: true })
    const { token } = await login.json() as { token: string }
    await call(env, '/api/progress', { method: 'PUT', json: { snapshot: { from: 'app' } }, bearer: token, origin: null })
    const got = await (await call(env, '/api/progress', { cookie: web })).json() as { snapshot: unknown }
    assert.deepEqual(got.snapshot, { from: 'app' })
  })

  it('拒絕：格式不對、過大、外站來源', async () => {
    const env = makeEnv()
    const sid = await registerEmail(env, 'a@b.co')
    assert.equal((await call(env, '/api/progress', { method: 'PUT', json: { snapshot: 'x' }, cookie: sid })).status, 400)
    const big = { blob: 'x'.repeat(1_000_001) }
    assert.equal((await call(env, '/api/progress', { method: 'PUT', json: { snapshot: big }, cookie: sid })).status, 413)
    assert.equal((await call(env, '/api/progress', {
      method: 'PUT', json: { snapshot: {} }, cookie: sid, origin: 'https://evil.example',
    })).status, 403)
  })
})

// ───────── Google Play 認領 ─────────

async function playEnv(): Promise<Env & { DB: ReturnType<typeof makeEnv>['DB'] }> {
  const pair = await crypto.subtle.generateKey(
    { name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' },
    true, ['sign', 'verify'])
  const der = Buffer.from(await crypto.subtle.exportKey('pkcs8', pair.privateKey)).toString('base64')
  const pem = `-----BEGIN PRIVATE KEY-----\n${der.match(/.{1,64}/g)!.join('\n')}\n-----END PRIVATE KEY-----\n`
  return makeEnv({
    PLAY_SERVICE_ACCOUNT_JSON: JSON.stringify({ client_email: 'sa@proj.iam.gserviceaccount.com', private_key: pem }),
  })
}

/** 假 Google：token 端點發 access token；purchases 端點回指定內容 */
function fakeGoogle(purchase: () => Response) {
  return mockFetch((url) => {
    if (url === 'https://oauth2.googleapis.com/token') return Response.json({ access_token: 'at-1', expires_in: 3600 })
    if (url.includes('/purchases/products/')) return purchase()
    return new Response('unexpected', { status: 500 })
  })
}

const claim = (env: Env, sid: string, token = 'purchase-token-1') =>
  call(env, '/api/play/claim', { json: { productId: 'full_unlock_family', purchaseToken: token }, cookie: sid })

const entitled = async (env: Env, sid: string) =>
  (await (await call(env, '/api/me', { cookie: sid })).json() as { entitled: boolean }).entitled

describe('Google Play 購買認領', () => {
  it('Play 確認已購買 → 帳號解鎖（網頁登入同帳號即解鎖）', async () => {
    const env = await playEnv()
    const sid = await registerEmail(env, 'a@b.co')
    const m = fakeGoogle(() => Response.json({ purchaseState: 0 }))
    restore = m.restore
    const r = await claim(env, sid)
    assert.deepEqual(await r.json(), { entitled: true })
    assert.equal(await entitled(env, sid), true)
    const api = m.calls.find(c => c.url.includes('/purchases/'))!
    assert.equal(api.url,
      'https://androidpublisher.googleapis.com/androidpublisher/v3/applications/com.kevin.kids_learn_app' +
      '/purchases/products/full_unlock_family/tokens/purchase-token-1')
    // 資料庫只存憑證雜湊，不存憑證本身
    const ref = env.DB.raw.prepare("SELECT ref FROM entitlements WHERE source = 'play'").get()!['ref'] as string
    assert.match(ref, /^[0-9a-f]{64}$/)
  })

  it('同一筆購買不能被第二個帳號認領', async () => {
    const env = await playEnv()
    const a = await registerEmail(env, 'a@b.co')
    const b = await registerEmail(env, 'b@b.co')
    restore = fakeGoogle(() => Response.json({ purchaseState: 0 })).restore
    await claim(env, a)
    assert.equal((await claim(env, b)).status, 409)
    assert.equal(await entitled(env, b), false)
  })

  it('Play 回已取消（退款）→ 撤銷已發的解鎖', async () => {
    const env = await playEnv()
    const sid = await registerEmail(env, 'a@b.co')
    let state = 0
    restore = fakeGoogle(() => Response.json({ purchaseState: state })).restore
    await claim(env, sid)
    assert.equal(await entitled(env, sid), true)
    state = 1
    assert.deepEqual(await (await claim(env, sid)).json(), { entitled: false, pending: false })
    assert.equal(await entitled(env, sid), false)
  })

  it('無效憑證不解鎖；Google 暫時失敗回 502 且不動既有解鎖', async () => {
    const env = await playEnv()
    const sid = await registerEmail(env, 'a@b.co')
    let res: () => Response = () => new Response('bad token', { status: 400 })
    restore = fakeGoogle(() => res()).restore
    assert.deepEqual(await (await claim(env, sid)).json(), { entitled: false })
    res = () => Response.json({ purchaseState: 0 })
    await claim(env, sid)
    res = () => new Response('boom', { status: 500 })
    assert.equal((await claim(env, sid)).status, 502)
    assert.equal(await entitled(env, sid), true)
  })

  it('擋：未登入、商品不對、伺服器未設定服務帳戶', async () => {
    const env = await playEnv()
    assert.equal((await call(env, '/api/play/claim', { json: { productId: 'full_unlock_family', purchaseToken: 't' } })).status, 401)
    const sid = await registerEmail(env, 'a@b.co')
    assert.equal((await call(env, '/api/play/claim', { json: { productId: 'other', purchaseToken: 't' }, cookie: sid })).status, 400)
    const bare = makeEnv()
    const sid2 = await registerEmail(bare, 'a@b.co')
    assert.equal((await claim(bare, sid2)).status, 503)
  })
})

describe('路由', () => {
  it('未知路徑 404、方法不對 405', async () => {
    const env = makeEnv()
    assert.equal((await call(env, '/api/nope')).status, 404)
    assert.equal((await call(env, '/api/me', { method: 'POST' })).status, 405)
  })

  it('/admin：未登入與一般使用者都是 404，管理員才看得到頁面', async () => {
    const env = makeEnv()
    assert.equal((await call(env, '/admin')).status, 404)
    const user = await registerEmail(env, 'user@b.co')
    assert.equal((await call(env, '/admin', { cookie: user })).status, 404)
    const admin = await registerEmail(env, 'admin@b.co')
    env.DB.raw.prepare("UPDATE users SET is_admin = 1 WHERE email = 'admin@b.co'").run()
    const page = await call(env, '/admin', { cookie: admin })
    assert.equal(page.status, 200)
    assert.match(page.headers.get('Content-Type')!, /text\/html/)
  })
})
