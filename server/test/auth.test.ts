import assert from 'node:assert/strict'
import { afterEach, describe, it } from 'node:test'

import { resetJwksCacheForTest } from '../src/auth.ts'
import { b64url } from '../src/util.ts'
import { call, makeEnv, mockFetch, registerEmail, sidOf } from './helpers.ts'

let restore: (() => void) | null = null
afterEach(() => { restore?.(); restore = null; resetJwksCacheForTest() })

describe('Email 註冊（驗證碼）', () => {
  it('驗證碼正確才建立帳號並登入', async () => {
    const env = makeEnv()
    const start = await call(env, '/api/auth/email/start', { json: { email: 'Mom@Example.com', password: 'password123' } })
    assert.equal(start.status, 200)
    const { devCode } = await start.json() as { devCode: string }
    assert.match(devCode, /^\d{6}$/)
    // 驗證前還沒有帳號
    assert.equal(env.DB.raw.prepare('SELECT COUNT(*) AS n FROM users').get()!['n'], 0)

    const verify = await call(env, '/api/auth/email/verify', { json: { email: 'mom@example.com', code: devCode } })
    assert.equal(verify.status, 200)
    const me = await call(env, '/api/me', { cookie: sidOf(verify) })
    const body = await me.json() as { user: { email: string; hasPassword: boolean }; entitled: boolean }
    assert.equal(body.user.email, 'mom@example.com')
    assert.equal(body.user.hasPassword, true)
    assert.equal(body.entitled, false)
  })

  it('正式環境（未開 DEV_SHOW_CODE）回應不含驗證碼', async () => {
    const env = makeEnv({ DEV_SHOW_CODE: undefined })
    const start = await call(env, '/api/auth/email/start', { json: { email: 'a@b.co', password: 'password123' } })
    assert.equal('devCode' in (await start.json() as object), false)
  })

  it('驗證碼錯誤不建立帳號；錯滿 5 次後正確的碼也失效', async () => {
    const env = makeEnv()
    const start = await call(env, '/api/auth/email/start', { json: { email: 'a@b.co', password: 'password123' } })
    const { devCode } = await start.json() as { devCode: string }
    const wrong = devCode === '000000' ? '000001' : '000000'
    for (let i = 0; i < 5; i++) {
      const r = await call(env, '/api/auth/email/verify', { json: { email: 'a@b.co', code: wrong } })
      assert.equal(r.status, 400)
    }
    const r = await call(env, '/api/auth/email/verify', { json: { email: 'a@b.co', code: devCode } })
    assert.equal(r.status, 400)
    assert.equal(env.DB.raw.prepare('SELECT COUNT(*) AS n FROM users').get()!['n'], 0)
  })

  it('過期的驗證碼無效', async () => {
    const env = makeEnv()
    const start = await call(env, '/api/auth/email/start', { json: { email: 'a@b.co', password: 'password123' } })
    const { devCode } = await start.json() as { devCode: string }
    env.DB.raw.prepare("UPDATE email_codes SET expires_at = '2000-01-01T00:00:00.000Z'").run()
    const r = await call(env, '/api/auth/email/verify', { json: { email: 'a@b.co', code: devCode } })
    assert.equal(r.status, 400)
  })

  it('已註冊的 Email 不能再註冊；密碼太短、Email 格式錯都擋', async () => {
    const env = makeEnv()
    await registerEmail(env, 'a@b.co')
    const again = await call(env, '/api/auth/email/start', { json: { email: 'a@b.co', password: 'password123' } })
    assert.equal(again.status, 409)
    assert.equal((await call(env, '/api/auth/email/start', { json: { email: 'x@y.co', password: 'short' } })).status, 400)
    assert.equal((await call(env, '/api/auth/email/start', { json: { email: 'not-an-email', password: 'password123' } })).status, 400)
  })

  it('同一信箱寄驗證碼有節流（10 分鐘 3 封）', async () => {
    const env = makeEnv()
    for (let i = 0; i < 3; i++) {
      assert.equal((await call(env, '/api/auth/email/start', { json: { email: 'a@b.co', password: 'password123' } })).status, 200)
    }
    assert.equal((await call(env, '/api/auth/email/start', { json: { email: 'a@b.co', password: 'password123' } })).status, 429)
  })

  it('外站來源的寫入請求一律 403', async () => {
    const env = makeEnv()
    const r = await call(env, '/api/auth/email/start', {
      json: { email: 'a@b.co', password: 'password123' }, origin: 'https://evil.example',
    })
    assert.equal(r.status, 403)
    const noOrigin = await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'x' }, origin: null })
    assert.equal(noOrigin.status, 403)
  })
})

describe('登入／登出／重設密碼', () => {
  it('密碼正確可登入，錯誤與不存在回同一訊息', async () => {
    const env = makeEnv()
    await registerEmail(env, 'a@b.co', 'password123')
    assert.equal((await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'password123' } })).status, 200)
    const bad = await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'wrong-password' } })
    const none = await call(env, '/api/auth/login', { json: { email: 'nobody@b.co', password: 'whatever1' } })
    assert.equal(bad.status, 401)
    assert.equal(none.status, 401)
    assert.deepEqual(await bad.json(), await none.json())
  })

  it('登入失敗超過次數後暫時鎖住', async () => {
    const env = makeEnv()
    await registerEmail(env, 'a@b.co', 'password123')
    for (let i = 0; i < 10; i++) await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'nope-nope' } })
    const r = await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'password123' } })
    assert.equal(r.status, 429)
  })

  it('App 用 X-Client: app 登入會拿到 token，可用 Bearer 呼叫（不需 Origin）', async () => {
    const env = makeEnv()
    await registerEmail(env, 'a@b.co', 'password123')
    const login = await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'password123' }, app: true })
    const { token } = await login.json() as { token: string }
    assert.ok(token)
    const me = await call(env, '/api/me', { bearer: token, origin: null })
    assert.equal((await me.json() as { user: { email: string } }).user.email, 'a@b.co')
    // 網頁登入的回應不外露 token
    const web = await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'password123' } })
    assert.equal('token' in (await web.json() as object), false)
  })

  it('登出後 session 失效', async () => {
    const env = makeEnv()
    const sid = await registerEmail(env, 'a@b.co')
    await call(env, '/api/auth/logout', { method: 'POST', cookie: sid })
    assert.equal((await (await call(env, '/api/me', { cookie: sid })).json() as { user: unknown }).user, null)
  })

  it('忘記密碼：驗證碼重設後舊 session 全失效、新密碼可登入', async () => {
    const env = makeEnv()
    const oldSid = await registerEmail(env, 'a@b.co', 'password123')
    const forgot = await call(env, '/api/auth/forgot', { json: { email: 'a@b.co' } })
    const { devCode } = await forgot.json() as { devCode: string }
    const reset = await call(env, '/api/auth/reset', { json: { email: 'a@b.co', code: devCode, password: 'new-password-1' } })
    assert.equal(reset.status, 200)
    assert.equal((await (await call(env, '/api/me', { cookie: oldSid })).json() as { user: unknown }).user, null)
    assert.equal((await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'new-password-1' } })).status, 200)
    assert.equal((await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'password123' } })).status, 401)
  })

  it('忘記密碼對不存在的信箱也回 200，且不產生驗證碼', async () => {
    const env = makeEnv()
    const r = await call(env, '/api/auth/forgot', { json: { email: 'nobody@b.co' } })
    assert.equal(r.status, 200)
    assert.equal('devCode' in (await r.json() as object), false)
    assert.equal(env.DB.raw.prepare('SELECT COUNT(*) AS n FROM email_codes').get()!['n'], 0)
  })
})

// ───────── Google ─────────

const idTokenOf = (claims: object) =>
  `${b64url(new TextEncoder().encode('{"alg":"RS256"}'))}.${b64url(new TextEncoder().encode(JSON.stringify(claims)))}.sig`

describe('Google 登入（網頁授權碼流程）', () => {
  it('state 不符拒絕；成功則建帳號並回首頁', async () => {
    const env = makeEnv()
    const start = await call(env, '/api/auth/google')
    assert.equal(start.status, 302)
    const loc = new URL(start.headers.get('Location')!)
    assert.equal(loc.searchParams.get('redirect_uri'), 'https://kids.example/api/auth/google/callback')
    const state = loc.searchParams.get('state')!
    const stateCookie = start.headers.getSetCookie()[0]!.split(';')[0]!

    const bad = await call(env, `/api/auth/google/callback?code=c&state=WRONG`, { cookie: stateCookie })
    assert.equal(bad.headers.get('Location'), '/?autherr=state')

    restore = mockFetch(() => Response.json({
      id_token: idTokenOf({ sub: 'g-123', email: 'Dad@Example.com', name: '爸爸' }),
    })).restore
    const ok = await call(env, `/api/auth/google/callback?code=c&state=${state}`, { cookie: stateCookie })
    assert.equal(ok.headers.get('Location'), '/?login=1')
    const me = await (await call(env, '/api/me', { cookie: sidOf(ok) })).json() as
      { user: { email: string; name: string; hasGoogle: boolean; hasPassword: boolean } }
    assert.deepEqual(me.user, { email: 'dad@example.com', name: '爸爸', hasPassword: false, hasGoogle: true, isAdmin: false })
  })

  it('同信箱先 Email 註冊、後 Google 登入 → 同一個帳號', async () => {
    const env = makeEnv()
    await registerEmail(env, 'a@b.co')
    const start = await call(env, '/api/auth/google')
    const state = new URL(start.headers.get('Location')!).searchParams.get('state')!
    restore = mockFetch(() => Response.json({ id_token: idTokenOf({ sub: 'g-1', email: 'a@b.co' }) })).restore
    const ok = await call(env, `/api/auth/google/callback?code=c&state=${state}`, {
      cookie: start.headers.getSetCookie()[0]!.split(';')[0]!,
    })
    const me = await (await call(env, '/api/me', { cookie: sidOf(ok) })).json() as
      { user: { hasGoogle: boolean; hasPassword: boolean } }
    assert.equal(me.user.hasGoogle && me.user.hasPassword, true)
    assert.equal(env.DB.raw.prepare('SELECT COUNT(*) AS n FROM users').get()!['n'], 1)
  })

  it('同信箱先 Google、後用 Email 註冊 → 補上密碼，仍是同一個帳號', async () => {
    const env = makeEnv()
    const start = await call(env, '/api/auth/google')
    const state = new URL(start.headers.get('Location')!).searchParams.get('state')!
    restore = mockFetch(() => Response.json({ id_token: idTokenOf({ sub: 'g-1', email: 'a@b.co' }) })).restore
    await call(env, `/api/auth/google/callback?code=c&state=${state}`, {
      cookie: start.headers.getSetCookie()[0]!.split(';')[0]!,
    })
    await registerEmail(env, 'a@b.co', 'password123')
    assert.equal(env.DB.raw.prepare('SELECT COUNT(*) AS n FROM users').get()!['n'], 1)
    assert.equal((await call(env, '/api/auth/login', { json: { email: 'a@b.co', password: 'password123' } })).status, 200)
  })
})

describe('Google 登入（App 的 ID token，需驗簽）', () => {
  async function signedToken(claims: object, kid = 'k1') {
    const pair = await crypto.subtle.generateKey(
      { name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' },
      true, ['sign', 'verify'])
    const enc = (o: object) => b64url(new TextEncoder().encode(JSON.stringify(o)))
    const unsigned = `${enc({ alg: 'RS256', kid })}.${enc(claims)}`
    const sig = await crypto.subtle.sign('RSASSA-PKCS1-v1_5', pair.privateKey, new TextEncoder().encode(unsigned))
    const jwk = await crypto.subtle.exportKey('jwk', pair.publicKey)
    return { token: `${unsigned}.${b64url(new Uint8Array(sig))}`, jwk: { ...jwk, kid } }
  }
  const good = () => ({
    iss: 'https://accounts.google.com', aud: 'client-id.apps.googleusercontent.com',
    exp: Math.floor(Date.now() / 1000) + 600, sub: 'g-9', email: 'App@Example.com', email_verified: true,
  })

  it('簽章與宣告都正確 → 登入並回 token', async () => {
    const env = makeEnv()
    const { token, jwk } = await signedToken(good())
    restore = mockFetch(() => Response.json({ keys: [jwk] })).restore
    const r = await call(env, '/api/auth/google/idtoken', { json: { idToken: token }, app: true, origin: null })
    assert.equal(r.status, 200)
    const body = await r.json() as { token: string; email: string }
    assert.equal(body.email, 'app@example.com')
    assert.ok(body.token)
  })

  it('拒絕：簽章被竄改、對象不符、已過期、非 Google 發行', async () => {
    const env = makeEnv()
    const cases: object[] = [
      { ...good(), aud: 'someone-else' },
      { ...good(), exp: Math.floor(Date.now() / 1000) - 10 },
      { ...good(), iss: 'https://evil.example' },
      { ...good(), email_verified: false },
    ]
    for (const claims of cases) {
      resetJwksCacheForTest()
      const { token, jwk } = await signedToken(claims)
      const m = mockFetch(() => Response.json({ keys: [jwk] }))
      const r = await call(env, '/api/auth/google/idtoken', { json: { idToken: token }, app: true, origin: null })
      m.restore()
      assert.equal(r.status, 401, JSON.stringify(claims))
    }
    // 內容被改但沿用舊簽章
    resetJwksCacheForTest()
    const { token, jwk } = await signedToken(good())
    const [h, , s] = token.split('.')
    const forged = `${h}.${b64url(new TextEncoder().encode(JSON.stringify({ ...good(), sub: 'attacker' })))}.${s}`
    restore = mockFetch(() => Response.json({ keys: [jwk] })).restore
    const r = await call(env, '/api/auth/google/idtoken', { json: { idToken: forged }, app: true, origin: null })
    assert.equal(r.status, 401)
  })

  it('沒有 X-Client: app 也不是本站來源 → 403', async () => {
    const env = makeEnv()
    const r = await call(env, '/api/auth/google/idtoken', { json: { idToken: 'x.y.z' }, origin: 'https://evil.example' })
    assert.equal(r.status, 403)
  })
})

describe('刪除帳號', () => {
  it('帳號、進度、權益、登入狀態全部清除；訂單保留但解除關聯', async () => {
    const env = makeEnv()
    const sid = await registerEmail(env, 'a@b.co')
    await call(env, '/api/progress', { method: 'PUT', json: { snapshot: { schema: 1 } }, cookie: sid })
    const uid = env.DB.raw.prepare('SELECT id FROM users').get()!['id'] as string
    env.DB.raw.prepare("INSERT INTO orders (trade_no, user_id, amount, status, created_at, updated_at) VALUES ('T1', ?, 350, 'paid', 'x', 'x')").run(uid)
    env.DB.raw.prepare("INSERT INTO entitlements (user_id, source, ref, granted_at) VALUES (?, 'ecpay', 'T1', 'x')").run(uid)

    const del = await call(env, '/api/account/delete', { method: 'POST', cookie: sid })
    assert.equal(del.status, 200)
    const n = (t: string) => env.DB.raw.prepare(`SELECT COUNT(*) AS n FROM ${t}`).get()!['n']
    assert.equal(n('users'), 0)
    assert.equal(n('sessions'), 0)
    assert.equal(n('progress'), 0)
    assert.equal(n('entitlements'), 0)
    assert.equal(env.DB.raw.prepare("SELECT user_id FROM orders WHERE trade_no = 'T1'").get()!['user_id'], null)
  })

  it('未登入不能刪', async () => {
    const env = makeEnv()
    assert.equal((await call(env, '/api/account/delete', { method: 'POST' })).status, 401)
  })
})
