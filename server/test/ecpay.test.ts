import assert from 'node:assert/strict'
import { afterEach, describe, it } from 'node:test'

import { checkMacValue, ecpayUrlEncode, newTradeNo, taipeiTradeDate } from '../src/ecpay.ts'
import type { Env } from '../src/util.ts'
import { IV, KEY, call, makeEnv, mockFetch, registerEmail } from './helpers.ts'

let restore: (() => void) | null = null
afterEach(() => { restore?.(); restore = null })

async function signed(p: Record<string, string>): Promise<Record<string, string>> {
  return { ...p, CheckMacValue: await checkMacValue(p, KEY, IV) }
}

function paidParams(tradeNo: string, over: Record<string, string> = {}): Record<string, string> {
  return {
    MerchantID: '3002607', MerchantTradeNo: tradeNo, RtnCode: '1', RtnMsg: '交易成功',
    TradeNo: '2612030123456789', TradeAmt: '350', PaymentDate: '2026/12/03 12:05:00',
    PaymentType: 'Credit_CreditCard', TradeDate: '2026/12/03 12:00:00', SimulatePaid: '0',
    gwsr: '13345678', ...over,
  }
}

async function createOrder(env: Env, sid: string): Promise<string> {
  const r = await call(env, '/api/order', { method: 'POST', cookie: sid })
  assert.equal(r.status, 200)
  return (await r.json() as { tradeNo: string }).tradeNo
}

const entitled = async (env: Env, sid: string) =>
  (await (await call(env, '/api/me', { cookie: sid })).json() as { entitled: boolean }).entitled

describe('CheckMacValue（綠界官方測試向量）', () => {
  it('URL encode 規則', () => {
    assert.equal(ecpayUrlEncode('Items (Special)~Test'), 'items+(special)%7etest')
    assert.equal(ecpayUrlEncode("Tom's Shop!"), 'tom%27s+shop!')
    assert.equal(ecpayUrlEncode('price=100&item=test*2'), 'price%3d100%26item%3dtest*2')
    assert.equal(ecpayUrlEncode('file_name-v2.0'), 'file_name-v2.0')
  })
  it('AIO 金流基線與特殊字元', async () => {
    assert.equal(await checkMacValue({
      MerchantID: '3002607', MerchantTradeNo: 'Test1234567890', MerchantTradeDate: '2025/01/01 12:00:00',
      PaymentType: 'aio', TotalAmount: '100', TradeDesc: '測試', ItemName: '測試商品',
      ReturnURL: 'https://example.com/notify', ChoosePayment: 'ALL', EncryptType: '1',
    }, KEY, IV), '291CBA324D31FB5A4BBBFDF2CFE5D32598524753AFD4959C3BF590C5B2F57FB2')
    assert.equal(await checkMacValue({ MerchantID: '3002607', ItemName: "Tom's Shop", TotalAmount: '100' }, KEY, IV),
      'CF0A3D4901D99459D8641516EC57210700E8A5C9AB26B1D021301E9CB93EF78D')
    assert.equal(await checkMacValue({ MerchantID: '3002607', ItemName: 'Test~Product', TotalAmount: '200' }, KEY, IV),
      'CEEAE01D2F9A8E74D4AC0DCE7735B046D73F35A5EC99558A31A2EE03159DA1C9')
    assert.equal(await checkMacValue({ MerchantID: '3002607', ItemName: 'My Test Product', TotalAmount: '300' }, KEY, IV),
      '7712A5E6EDC3B57086063C88568084C66CE882A21D40E74DE5ACA3B478C6F316')
  })
  it('訂單編號 ≤20 英數；交易時間為台北時間', () => {
    for (let i = 0; i < 50; i++) assert.match(newTradeNo(), /^[A-Z0-9]{10,20}$/)
    assert.equal(taipeiTradeDate(Date.UTC(2026, 11, 3, 16, 5, 9)), '2026/12/04 00:05:09')
  })
})

describe('建立訂單', () => {
  it('未登入不能建單', async () => {
    const env = makeEnv()
    assert.equal((await call(env, '/api/order', { method: 'POST' })).status, 401)
  })

  it('回傳的綠界參數：只開信用卡、金額 350、檢查碼正確、回呼網址指向本站', async () => {
    const env = makeEnv()
    const sid = await registerEmail(env, 'a@b.co')
    const r = await call(env, '/api/order', { method: 'POST', cookie: sid })
    const body = await r.json() as { action: string; params: Record<string, string> }
    assert.equal(body.action, 'https://payment-stage.ecpay.com.tw/Cashier/AioCheckOut/V5')
    assert.equal(body.params['ChoosePayment'], 'Credit')
    assert.equal(body.params['TotalAmount'], '350')
    assert.equal(body.params['NeedExtraPaidInfo'], 'Y')
    assert.equal(body.params['ReturnURL'], 'https://kids.example/api/ecpay/notify')
    assert.equal(body.params['OrderResultURL'], 'https://kids.example/api/ecpay/result')
    assert.equal(body.params['CheckMacValue'], await checkMacValue(body.params, KEY, IV))
  })

  it('ECPAY_ENV=prod 時打正式站', async () => {
    const env = makeEnv({ ECPAY_ENV: 'prod' })
    const sid = await registerEmail(env, 'a@b.co')
    const body = await (await call(env, '/api/order', { method: 'POST', cookie: sid })).json() as { action: string }
    assert.equal(body.action, 'https://payment.ecpay.com.tw/Cashier/AioCheckOut/V5')
  })
})

describe('付款通知（notify）', () => {
  it('付款成功 → 訂單 paid、帳號解鎖；重複通知不出錯', async () => {
    const env = makeEnv()
    const sid = await registerEmail(env, 'a@b.co')
    const no = await createOrder(env, sid)
    assert.equal(await entitled(env, sid), false)
    for (let i = 0; i < 2; i++) {
      const r = await call(env, '/api/ecpay/notify', { form: await signed(paidParams(no)), origin: null })
      assert.equal(await r.text(), '1|OK')
    }
    assert.equal(await entitled(env, sid), true)
    const row = env.DB.raw.prepare('SELECT status, gwsr, ecpay_trade_no FROM orders WHERE trade_no = ?').get(no)!
    assert.deepEqual({ ...row }, { status: 'paid', gwsr: '13345678', ecpay_trade_no: '2612030123456789' })
  })

  it('已解鎖的帳號不能重複購買', async () => {
    const env = makeEnv()
    const sid = await registerEmail(env, 'a@b.co')
    const no = await createOrder(env, sid)
    await call(env, '/api/ecpay/notify', { form: await signed(paidParams(no)), origin: null })
    const again = await call(env, '/api/order', { method: 'POST', cookie: sid })
    assert.equal(again.status, 409)
    assert.equal((await again.json() as { alreadyOwned: boolean }).alreadyOwned, true)
  })

  it('檢查碼錯誤 → 400 且不解鎖', async () => {
    const env = makeEnv()
    const sid = await registerEmail(env, 'a@b.co')
    const no = await createOrder(env, sid)
    const r = await call(env, '/api/ecpay/notify', { form: { ...paidParams(no), CheckMacValue: 'A'.repeat(64) }, origin: null })
    assert.equal(r.status, 400)
    assert.equal(await entitled(env, sid), false)
  })

  it('金額不符 → 拒絕入帳', async () => {
    const env = makeEnv()
    const sid = await registerEmail(env, 'a@b.co')
    const no = await createOrder(env, sid)
    const r = await call(env, '/api/ecpay/notify', { form: await signed(paidParams(no, { TradeAmt: '1' })), origin: null })
    assert.equal(r.status, 400)
    assert.equal(await entitled(env, sid), false)
  })

  it('付款失敗（RtnCode≠1）→ 記錄原因、不解鎖', async () => {
    const env = makeEnv()
    const sid = await registerEmail(env, 'a@b.co')
    const no = await createOrder(env, sid)
    const r = await call(env, '/api/ecpay/notify', {
      form: await signed(paidParams(no, { RtnCode: '10100058', RtnMsg: '付款失敗' })), origin: null,
    })
    assert.equal(await r.text(), '1|OK')
    assert.equal(await entitled(env, sid), false)
    assert.equal(env.DB.raw.prepare('SELECT rtn_msg FROM orders WHERE trade_no = ?').get(no)!['rtn_msg'], '付款失敗')
  })

  it('模擬付款：測試環境入帳、正式環境不入帳', async () => {
    const stage = makeEnv()
    const sid1 = await registerEmail(stage, 'a@b.co')
    const no1 = await createOrder(stage, sid1)
    await call(stage, '/api/ecpay/notify', { form: await signed(paidParams(no1, { SimulatePaid: '1' })), origin: null })
    assert.equal(await entitled(stage, sid1), true)

    const prod = makeEnv({ ECPAY_ENV: 'prod' })
    const sid2 = await registerEmail(prod, 'a@b.co')
    const no2 = await createOrder(prod, sid2)
    const r = await call(prod, '/api/ecpay/notify', { form: await signed(paidParams(no2, { SimulatePaid: '1' })), origin: null })
    assert.equal(await r.text(), '1|OK')
    assert.equal(await entitled(prod, sid2), false)
  })

  it('查無訂單 → 404', async () => {
    const env = makeEnv()
    const r = await call(env, '/api/ecpay/notify', { form: await signed(paidParams('NOPE')), origin: null })
    assert.equal(r.status, 404)
  })
})

describe('瀏覽器回站（result）', () => {
  it('成功 → 入帳並導回 /?paid=1；失敗 → /?paid=0；檢查碼錯 → /?paid=err', async () => {
    const env = makeEnv()
    const sid = await registerEmail(env, 'a@b.co')
    const no = await createOrder(env, sid)
    const bad = await call(env, '/api/ecpay/result', { form: { ...paidParams(no), CheckMacValue: 'x' }, origin: 'https://payment-stage.ecpay.com.tw' })
    assert.equal(bad.headers.get('Location'), '/?paid=err')
    const fail = await call(env, '/api/ecpay/result', { form: await signed(paidParams(no, { RtnCode: '0' })), origin: null })
    assert.equal(fail.headers.get('Location'), '/?paid=0')
    const ok = await call(env, '/api/ecpay/result', { form: await signed(paidParams(no)), origin: 'https://payment-stage.ecpay.com.tw' })
    assert.equal(ok.status, 303)
    assert.equal(ok.headers.get('Location'), '/?paid=1')
    assert.equal(await entitled(env, sid), true)
  })
})

// ───────── 退款 ─────────

async function paidOrder(env: Env & { DB: ReturnType<typeof makeEnv>['DB'] }, over: Record<string, string> = {}) {
  const buyer = await registerEmail(env, 'buyer@b.co')
  const no = await createOrder(env, buyer)
  await call(env, '/api/ecpay/notify', { form: await signed(paidParams(no, over)), origin: null })
  const admin = await registerEmail(env, 'admin@b.co')
  env.DB.raw.prepare("UPDATE users SET is_admin = 1 WHERE email = 'admin@b.co'").run()
  return { buyer, admin, no }
}

/** 假綠界：QueryTrade 回指定狀態，DoAction 依序回成功或失敗 */
function fakeEcpay(status: string, closeData: object[] = [], doActionOk = true) {
  return mockFetch((url) => {
    if (url.endsWith('/CreditDetail/QueryTrade/V2')) {
      return Response.json({ RtnMsg: '', RtnValue: { TradeID: '1', amount: '350', status, close_data: closeData } })
    }
    if (url.endsWith('/CreditDetail/DoAction')) {
      return new Response(doActionOk
        ? 'MerchantID=3002607&MerchantTradeNo=X&TradeNo=Y&RtnCode=1&RtnMsg=OK'
        : 'MerchantID=3002607&RtnCode=0&RtnMsg=餘額不足')
    }
    return new Response('unexpected', { status: 500 })
  })
}

const actionsSent = (calls: { url: string; body: string }[]) =>
  calls.filter(c => c.url.endsWith('/DoAction')).map(c => new URLSearchParams(c.body).get('Action'))

describe('管理：退款', () => {
  it('非管理員看不到端點（404）', async () => {
    const env = makeEnv()
    const { buyer, no } = await paidOrder(env)
    assert.equal((await call(env, '/api/admin/orders', { cookie: buyer })).status, 404)
    assert.equal((await call(env, '/api/admin/refund', { json: { tradeNo: no }, cookie: buyer })).status, 404)
    assert.equal((await call(env, '/api/admin/orders')).status, 404)
  })

  it('管理員可列出訂單（含買家 email）', async () => {
    const env = makeEnv()
    const { admin, no } = await paidOrder(env)
    const r = await call(env, '/api/admin/orders', { cookie: admin })
    const { orders } = await r.json() as { orders: { trade_no: string; email: string; status: string }[] }
    assert.equal(orders.length, 1)
    assert.deepEqual([orders[0]!.trade_no, orders[0]!.email, orders[0]!.status], [no, 'buyer@b.co', 'paid'])
  })

  it('已關帳 → 送 R（退刷），成功後訂單 refunded、解鎖被撤銷', async () => {
    const env = makeEnv({ ECPAY_CREDIT_CHECK_CODE: '59997889' })
    const { buyer, admin, no } = await paidOrder(env)
    const m = fakeEcpay('已關帳', [{ status: '已關帳', amount: '350' }])
    restore = m.restore
    const r = await call(env, '/api/admin/refund', { json: { tradeNo: no }, cookie: admin })
    assert.equal(r.status, 200)
    assert.deepEqual(actionsSent(m.calls), ['R'])
    assert.equal(await entitled(env, buyer), false)
    assert.equal(env.DB.raw.prepare('SELECT status FROM orders WHERE trade_no = ?').get(no)!['status'], 'refunded')
    // 送給綠界的參數帶正確檢查碼與查詢所需欄位
    const q = new URLSearchParams(m.calls[0]!.body)
    assert.equal(q.get('CreditRefundId'), '13345678')
    assert.equal(q.get('CreditCheckCode'), '59997889')
    const sent = Object.fromEntries(q)
    assert.equal(sent['CheckMacValue'], await checkMacValue(sent, KEY, IV))
  })

  it('要關帳 → 先 E（取消）再 N（放棄）；已授權 → N', async () => {
    const env1 = makeEnv({ ECPAY_CREDIT_CHECK_CODE: '1' })
    const a = await paidOrder(env1)
    const m1 = fakeEcpay('已授權', [{ status: '要關帳', amount: '350' }])
    await call(env1, '/api/admin/refund', { json: { tradeNo: a.no }, cookie: a.admin })
    m1.restore()
    assert.deepEqual(actionsSent(m1.calls), ['E', 'N'])

    const env2 = makeEnv({ ECPAY_CREDIT_CHECK_CODE: '1' })
    const b = await paidOrder(env2)
    const m2 = fakeEcpay('已授權')
    await call(env2, '/api/admin/refund', { json: { tradeNo: b.no }, cookie: b.admin })
    m2.restore()
    assert.deepEqual(actionsSent(m2.calls), ['N'])
  })

  it('綠界退款失敗 → 502、訂單與解鎖都不變', async () => {
    const env = makeEnv({ ECPAY_CREDIT_CHECK_CODE: '1' })
    const { buyer, admin, no } = await paidOrder(env)
    restore = fakeEcpay('已關帳', [{ status: '已關帳', amount: '350' }], false).restore
    const r = await call(env, '/api/admin/refund', { json: { tradeNo: no }, cookie: admin })
    assert.equal(r.status, 502)
    assert.match((await r.json() as { error: string }).error, /餘額不足/)
    assert.equal(await entitled(env, buyer), true)
    assert.equal(env.DB.raw.prepare('SELECT status FROM orders WHERE trade_no = ?').get(no)!['status'], 'paid')
  })

  it('交易狀態無法退款（已取消）→ 502、不變', async () => {
    const env = makeEnv({ ECPAY_CREDIT_CHECK_CODE: '1' })
    const { buyer, admin, no } = await paidOrder(env)
    restore = fakeEcpay('已取消').restore
    assert.equal((await call(env, '/api/admin/refund', { json: { tradeNo: no }, cookie: admin })).status, 502)
    assert.equal(await entitled(env, buyer), true)
  })

  it('沒設商家檢查碼 → 409 要求走手動；手動模式不呼叫綠界、只撤銷', async () => {
    const env = makeEnv()
    const { buyer, admin, no } = await paidOrder(env)
    const m = mockFetch(() => new Response('should not be called', { status: 500 }))
    restore = m.restore
    const auto = await call(env, '/api/admin/refund', { json: { tradeNo: no }, cookie: admin })
    assert.equal(auto.status, 409)
    assert.equal(await entitled(env, buyer), true)
    const manual = await call(env, '/api/admin/refund', { json: { tradeNo: no, manual: true }, cookie: admin })
    assert.equal(manual.status, 200)
    assert.equal(m.calls.length, 0)
    assert.equal(await entitled(env, buyer), false)
  })

  it('模擬付款的訂單退款不呼叫綠界；退過不能再退；退款後可重新購買', async () => {
    const env = makeEnv()
    const { buyer, admin, no } = await paidOrder(env, { SimulatePaid: '1' })
    const m = mockFetch(() => new Response('should not be called', { status: 500 }))
    restore = m.restore
    const r = await call(env, '/api/admin/refund', { json: { tradeNo: no }, cookie: admin })
    assert.equal((await r.json() as { mode: string }).mode, 'simulated')
    assert.equal(m.calls.length, 0)
    assert.equal((await call(env, '/api/admin/refund', { json: { tradeNo: no }, cookie: admin })).status, 409)
    // 重新購買 → 再次解鎖
    const no2 = await createOrder(env, buyer)
    await call(env, '/api/ecpay/notify', { form: await signed(paidParams(no2)), origin: null })
    assert.equal(await entitled(env, buyer), true)
    assert.equal(env.DB.raw.prepare('SELECT COUNT(*) AS n FROM admin_audit').get()!['n'], 1)
  })
})
