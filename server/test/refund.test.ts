import assert from 'node:assert/strict'
import { afterEach, describe, it } from 'node:test'

import { checkMacValue } from '../src/ecpay.ts'
import worker from '../src/index.ts'
import { refundDeadline } from '../src/refund.ts'
import type { Env } from '../src/util.ts'
import { IV, KEY, ORIGIN, call, makeEnv, mockFetch, registerEmail } from './helpers.ts'

type TestEnv = ReturnType<typeof makeEnv>
let restore: (() => void) | null = null
afterEach(() => { restore?.(); restore = null })

async function buy(env: Env, cookie: string): Promise<string> {
  const { tradeNo } = await (await call(env, '/api/order', { method: 'POST', cookie })).json() as { tradeNo: string }
  const p: Record<string, string> = {
    MerchantID: '3002607', MerchantTradeNo: tradeNo, RtnCode: '1', RtnMsg: 'ok', TradeNo: '26120301', TradeAmt: '350',
    PaymentType: 'Credit_CreditCard', SimulatePaid: '0', gwsr: '1',
  }
  p['CheckMacValue'] = await checkMacValue(p, KEY, IV)
  assert.equal(await (await call(env, '/api/ecpay/notify', { form: p, origin: null })).text(), '1|OK')
  return tradeNo
}

const me = async (env: Env, cookie: string) =>
  await (await call(env, '/api/me', { cookie })).json() as
    { entitled: boolean; refund: { state: string; until?: string; amount: number } | null }
const ask = (env: Env, cookie?: string) => call(env, '/api/refund/request', { json: {}, cookie })
const status = (env: TestEnv, no: string) =>
  env.DB.raw.prepare('SELECT status FROM orders WHERE trade_no = ?').get(no)!['status']
const paidDaysAgo = (env: TestEnv, no: string, days: number) =>
  env.DB.raw.prepare('UPDATE orders SET paid_at = ? WHERE trade_no = ?')
    .run(new Date(Date.now() - days * 86400_000).toISOString(), no)
async function admin(env: TestEnv): Promise<string> {
  const c = await registerEmail(env, 'admin@b.co')
  env.DB.raw.prepare("UPDATE users SET is_admin = 1 WHERE email = 'admin@b.co'").run()
  return c
}

describe('自助退款', () => {
  it('期限算到付款後第 7 天的台灣時間午夜', () => {
    // 台灣 12/17 23:30 付款 → 12/24 整天都可退
    assert.equal(new Date(refundDeadline('2026-12-17T15:30:00.000Z')).toISOString(), '2026-12-24T16:00:00.000Z')
    // 台灣 12/18 00:30 付款
    assert.equal(new Date(refundDeadline('2026-12-17T16:30:00.000Z')).toISOString(), '2026-12-25T16:00:00.000Z')
  })

  it('申請 → 立刻上鎖、訂單待退款；重複按不重複記錄；管理員標記完成', async () => {
    const env = makeEnv()
    const buyer = await registerEmail(env, 'buyer@b.co')
    assert.equal((await me(env, buyer)).refund, null)
    const no = await buy(env, buyer)
    const before = await me(env, buyer)
    assert.deepEqual([before.entitled, before.refund?.state, before.refund?.amount], [true, 'available', 350])
    assert.match(before.refund!.until!, /^\d{4}-\d\d-\d\d$/)

    assert.equal((await ask(env, buyer)).status, 200)
    assert.equal((await ask(env, buyer)).status, 200)
    const after = await me(env, buyer)
    assert.deepEqual([after.entitled, after.refund?.state, status(env, no)], [false, 'requested', 'refund_requested'])
    assert.equal(env.DB.raw.prepare('SELECT COUNT(*) AS n FROM admin_audit').get()!['n'], 1)

    const a = await admin(env)
    assert.equal((await call(env, '/api/admin/refund', { json: { tradeNo: no, manual: true }, cookie: a })).status, 200)
    assert.equal(status(env, no), 'refunded')
    assert.equal((await me(env, buyer)).refund, null)
  })

  it('綠界晚到的重複付款通知不會把退款中的帳號重新解鎖', async () => {
    const env = makeEnv()
    const buyer = await registerEmail(env, 'buyer@b.co')
    const no = await buy(env, buyer)
    await ask(env, buyer)
    const p: Record<string, string> = { MerchantTradeNo: no, RtnCode: '1', TradeAmt: '350', SimulatePaid: '0' }
    p['CheckMacValue'] = await checkMacValue(p, KEY, IV)
    await call(env, '/api/ecpay/notify', { form: p, origin: null })
    assert.deepEqual([(await me(env, buyer)).entitled, status(env, no)], [false, 'refund_requested'])
  })

  it('超過期限、未登入、沒買過、跨站請求都不能申請', async () => {
    const env = makeEnv()
    const buyer = await registerEmail(env, 'buyer@b.co')
    assert.equal((await ask(env)).status, 401)
    assert.equal((await ask(env, buyer)).status, 404)
    const no = await buy(env, buyer)
    assert.equal((await call(env, '/api/refund/request', { json: {}, cookie: buyer, origin: 'https://evil.example' })).status, 403)
    paidDaysAgo(env, no, 9)
    assert.equal((await me(env, buyer)).refund, null)
    assert.equal((await ask(env, buyer)).status, 409)
    assert.deepEqual([(await me(env, buyer)).entitled, status(env, no)], [true, 'paid'])
  })

  it('每個帳號限自助一次；退款中重新購買後，舊單結案不影響新的解鎖', async () => {
    const env = makeEnv()
    const buyer = await registerEmail(env, 'buyer@b.co')
    const first = await buy(env, buyer)
    await ask(env, buyer)
    await buy(env, buyer)
    const a = await admin(env)
    await call(env, '/api/admin/refund', { json: { tradeNo: first, manual: true }, cookie: a })
    const now = await me(env, buyer)
    assert.deepEqual([now.entitled, now.refund], [true, null])
    const again = await ask(env, buyer)
    assert.equal(again.status, 409)
    assert.match((await again.json() as { error: string }).error, /一次/)
  })

  it('VIP 沒有購買紀錄，不會出現退款', async () => {
    const env = makeEnv({ VIP_EMAILS: 'vip@b.co' })
    const vip = await registerEmail(env, 'vip@b.co')
    assert.deepEqual([(await me(env, vip)).entitled, (await me(env, vip)).refund], [true, null])
  })

  it('待退款排在管理列表最前面；申請與完成都會寄信', async () => {
    const env = makeEnv({ RESEND_API_KEY: 'k', MAIL_FROM: 'x <x@b.co>' })
    const m = mockFetch(() => Response.json({ id: '1' }))
    restore = m.restore
    const buyer = await registerEmail(env, 'buyer@b.co')
    const a = await admin(env)
    const no = await buy(env, buyer)
    env.DB.raw.prepare("UPDATE orders SET created_at = '2020-01-01' WHERE trade_no = ?").run(no)
    await buy(env, a)
    m.calls.length = 0

    const jobs: Promise<unknown>[] = []
    const ctx = { waitUntil: (p: Promise<unknown>) => { jobs.push(p) } }
    const post = (path: string, cookie: string, body: object) => worker.fetch(new Request(ORIGIN + path, {
      method: 'POST', headers: { Origin: ORIGIN, Cookie: cookie, 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    }), env, ctx)
    await post('/api/refund/request', buyer, {})
    await Promise.all(jobs)
    const sentTo = () => m.calls.map(c => (JSON.parse(c.body) as { to: string[] }).to[0])
    assert.deepEqual(sentTo(), ['buyer@b.co', 'admin@b.co'])

    const { orders } = await (await call(env, '/api/admin/orders', { cookie: a })).json() as { orders: { trade_no: string }[] }
    assert.equal(orders[0]!.trade_no, no)

    await post('/api/admin/refund', a, { tradeNo: no, manual: true })
    await Promise.all(jobs)
    assert.deepEqual(sentTo(), ['buyer@b.co', 'admin@b.co', 'buyer@b.co'])
  })
})

describe('舊網址轉址', () => {
  const env = makeEnv({ ASSETS: { fetch: async () => new Response('home') } })
  const get = (u: string) => worker.fetch(new Request(u), env)
  it('舊網址頁面 301 到正式網址並保留參數；API 不轉', async () => {
    const r = await get('https://penguin-learn.acct.workers.dev/?paid=1')
    assert.deepEqual([r.status, r.headers.get('Location')], [301, 'https://penguinplaypark.com/?paid=1'])
    assert.equal((await get('https://penguin-learn.acct.workers.dev/admin')).headers.get('Location'), 'https://penguinplaypark.com/admin')
    assert.equal((await get('https://penguin-learn.acct.workers.dev/api/me')).status, 200)
  })
  it('正式網址與預覽網址照常出首頁', async () => {
    for (const u of ['https://penguinplaypark.com/', 'https://abc123-penguin-learn.acct.workers.dev/']) {
      assert.equal(await (await get(u)).text(), 'home')
    }
  })
})
