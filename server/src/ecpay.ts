// ═══════════ 綠界（ECPay）全方位金流：完整版買斷（只開信用卡） ═══════════
// 流程：
//   1. POST /api/order          已登入的家長建單 → 回綠界 AioCheckOut 表單參數（前端 form POST 導去付款頁）
//   2. POST /api/ecpay/notify   綠界伺服器對伺服器付款結果通知（ReturnURL）→ 入帳＋發解鎖權益，回「1|OK」
//   3. POST /api/ecpay/result   使用者瀏覽器帶結果回站（OrderResultURL）→ 303 回首頁
// 解鎖權益掛在「帳號」上（entitlements 表），所以換裝置、清瀏覽器資料後重新登入即還原。
//
// 金鑰鐵則：HashKey/HashIV/MerchantID 一律走 env（正式值在 CF 後台設 Secret；本地 .dev.vars）。
// 測試環境（ECPAY_ENV 未設或非 'prod'）打 payment-stage。
//
// CheckMacValue（沿用 overtime-proof 已用官方測試向量驗過的實作）：
// 參數 A-Z 排序 → HashKey=..&參數&HashIV=.. → PHP 式 urlencode → 全轉小寫
// → .NET 例外字元還原（- _ . ! * ( )）→ SHA256 → 轉大寫。

import { currentUser, isEntitled } from './auth.ts'
import { json, nowIso, writeAllowed, type D1Db, type Env } from './util.ts'

/** 完整版售價（NT$）。與 Google Play 商品同價（Kevin 2026-12-03 拍板）。 */
export const FULL_UNLOCK_PRICE = 350

export interface OrderRow {
  trade_no: string; user_id: string | null; amount: number; status: 'pending' | 'paid' | 'refund_requested' | 'refunded'
  ecpay_trade_no: string | null; gwsr: string | null; payment_type: string | null
  rtn_code: string | null; rtn_msg: string | null; simulate_paid: number
  paid_at: string | null; refunded_at: string | null; created_at: string; updated_at: string
}

// ───────────────────────── CheckMacValue ─────────────────────────

/** 對齊 PHP urlencode()：空格→+，encodeURIComponent 不編的 !'()* 手動編碼 */
function phpUrlencode(s: string): string {
  return encodeURIComponent(s)
    .replace(/!/g, '%21').replace(/'/g, '%27').replace(/\(/g, '%28')
    .replace(/\)/g, '%29').replace(/\*/g, '%2A').replace(/%20/g, '+')
}

/** 綠界 CMV 專用 URL encode */
export function ecpayUrlEncode(s: string): string {
  let e = phpUrlencode(s).replace(/~/g, '%7E').toLowerCase()
  for (const [from, to] of [
    ['%2d', '-'], ['%5f', '_'], ['%2e', '.'], ['%21', '!'], ['%2a', '*'], ['%28', '('], ['%29', ')'],
  ] as const) e = e.split(from).join(to)
  return e
}

/** 綠界檢查碼（SHA256）：params 不含 CheckMacValue 本身 */
export async function checkMacValue(
  params: Record<string, string>, hashKey: string, hashIV: string,
): Promise<string> {
  const keys = Object.keys(params)
    .filter(k => k !== 'CheckMacValue')
    .sort((a, b) => {
      const la = a.toLowerCase(), lb = b.toLowerCase()
      return la < lb ? -1 : la > lb ? 1 : 0
    })
  const raw = `HashKey=${hashKey}&${keys.map(k => `${k}=${params[k]}`).join('&')}&HashIV=${hashIV}`
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(ecpayUrlEncode(raw)))
  return [...new Uint8Array(digest)].map(b => b.toString(16).padStart(2, '0')).join('').toUpperCase()
}

export async function verifyCheckMac(
  params: Record<string, string>, hashKey: string, hashIV: string,
): Promise<boolean> {
  const given = params['CheckMacValue']
  if (!given) return false
  return given.toUpperCase() === await checkMacValue(params, hashKey, hashIV)
}

// ───────────────────────── 共用 ─────────────────────────

/** 綠界 MerchantTradeDate 用台灣時間（UTC+8，無日光節約） */
export function taipeiTradeDate(epochMs: number): string {
  const d = new Date(epochMs + 8 * 3600_000)
  const p = (n: number) => String(n).padStart(2, '0')
  return `${d.getUTCFullYear()}/${p(d.getUTCMonth() + 1)}/${p(d.getUTCDate())} ` +
    `${p(d.getUTCHours())}:${p(d.getUTCMinutes())}:${p(d.getUTCSeconds())}`
}

/** 訂單編號：≤20 英數、不可重複（綠界規格）。KL＋時戳36進位＋亂數 */
export function newTradeNo(): string {
  const r = new Uint32Array(1)
  crypto.getRandomValues(r)
  return `KL${Date.now().toString(36)}${r[0]!.toString(36).padStart(7, '0').slice(0, 6)}`.toUpperCase()
}

export function ecpayBase(env: Env): string {
  return env.ECPAY_ENV === 'prod' ? 'https://payment.ecpay.com.tw' : 'https://payment-stage.ecpay.com.tw'
}

function envError(env: Env): string | null {
  if (!env.ECPAY_MERCHANT_ID || !env.ECPAY_HASH_KEY || !env.ECPAY_HASH_IV) {
    return '伺服器未設定綠界金流參數（ECPAY_MERCHANT_ID / ECPAY_HASH_KEY / ECPAY_HASH_IV）'
  }
  if (!env.DB) return '伺服器未綁定 D1 資料庫'
  return null
}

async function formParams(request: Request): Promise<Record<string, string>> {
  const fd = await request.formData()
  const out: Record<string, string> = {}
  fd.forEach((v, k) => { out[k] = String(v) })
  return out
}

export async function getOrder(db: D1Db, tradeNo: string): Promise<OrderRow | null> {
  return db.prepare('SELECT * FROM orders WHERE trade_no = ?').bind(tradeNo).first<OrderRow>()
}

/**
 * Webhook 失敗一律寫 log：這些分支只回一個狀態碼給綠界，對我們與使用者都是靜默的——
 * 錢可能已經扣了但解鎖沒發。不入 log：CheckMacValue 與金鑰。
 */
function logFailure(scope: string, reason: string, p: Record<string, string>, extra?: Record<string, unknown>): void {
  console.error(`[ecpay] ${scope} ${reason}`, {
    merchantTradeNo: p['MerchantTradeNo'] ?? '', ecpayTradeNo: p['TradeNo'] ?? '',
    rtnCode: p['RtnCode'] ?? '', rtnMsg: p['RtnMsg'] ?? '', amount: p['TradeAmt'] ?? '', ...extra,
  })
}

// ───────────────────────── 1. 建立訂單 ─────────────────────────

/** POST /api/order — 需登入；回綠界表單參數，前端自行 form POST 導頁 */
export async function handleOrderCreate(request: Request, env: Env): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  const err = envError(env)
  if (err) return json(500, { error: err })
  const user = await currentUser(request, env)
  if (!user) return json(401, { error: '請先登入再購買' })
  if (await isEntitled(env, user)) return json(409, { error: '這個帳號已經擁有完整版', alreadyOwned: true })

  const tradeNo = newTradeNo()
  const now = nowIso()
  const base = new URL(request.url).origin
  const params: Record<string, string> = {
    MerchantID: env.ECPAY_MERCHANT_ID!,
    MerchantTradeNo: tradeNo,
    MerchantTradeDate: taipeiTradeDate(Date.now()),
    PaymentType: 'aio',
    TotalAmount: String(FULL_UNLOCK_PRICE),
    TradeDesc: '寶貝學習樂園 完整版',
    ItemName: '寶貝學習樂園 完整版（一次買斷）',
    ReturnURL: `${base}/api/ecpay/notify`,
    OrderResultURL: `${base}/api/ecpay/result`,
    ClientBackURL: `${base}/`,
    // 只開信用卡（Kevin 2026-12-03 拍板）：即時入帳，不必處理 ATM 取號與非同步繳費
    ChoosePayment: 'Credit',
    // Y＝付款通知會多帶信用卡授權單號 gwsr，退款前查詢交易狀態要用
    NeedExtraPaidInfo: 'Y',
    EncryptType: '1',
  }
  params['CheckMacValue'] = await checkMacValue(params, env.ECPAY_HASH_KEY!, env.ECPAY_HASH_IV!)

  await env.DB!.prepare(
    'INSERT INTO orders (trade_no, user_id, amount, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)')
    .bind(tradeNo, user.id, FULL_UNLOCK_PRICE, 'pending', now, now).run()

  return json(200, { tradeNo, action: `${ecpayBase(env)}/Cashier/AioCheckOut/V5`, params })
}

// ───────────────────────── 2. 入帳 ─────────────────────────

/**
 * 標記已付款並發解鎖權益（notify 與 result 共用；冪等——重複通知不改變結果）。
 * 兩句在同一個交易內：不會出現「訂單已付款但權益沒發」的半套狀態。
 */
async function markPaid(db: D1Db, order: OrderRow, p: Record<string, string>): Promise<void> {
  if (order.status !== 'pending') return
  const now = nowIso()
  const statements = [
    db.prepare(
      'UPDATE orders SET status = ?, paid_at = ?, ecpay_trade_no = ?, gwsr = ?, payment_type = ?, ' +
      'rtn_code = ?, rtn_msg = ?, simulate_paid = ?, updated_at = ? WHERE trade_no = ? AND status = ?')
      .bind('paid', now, p['TradeNo'] ?? '', p['gwsr'] ?? null, p['PaymentType'] ?? '',
        p['RtnCode'] ?? '', p['RtnMsg'] ?? '', p['SimulatePaid'] === '1' ? 1 : 0, now, order.trade_no, 'pending'),
  ]
  if (order.user_id) {
    statements.push(db.prepare(
      'INSERT INTO entitlements (user_id, source, ref, granted_at, revoked_at) VALUES (?, ?, ?, ?, NULL) ' +
      'ON CONFLICT(user_id, source) DO UPDATE SET ref = excluded.ref, granted_at = excluded.granted_at, revoked_at = NULL')
      .bind(order.user_id, 'ecpay', order.trade_no, now))
  }
  await db.batch(statements)
}

async function noteFailure(db: D1Db, tradeNo: string, p: Record<string, string>, msg?: string): Promise<void> {
  await db.prepare('UPDATE orders SET rtn_code = ?, rtn_msg = ?, updated_at = ? WHERE trade_no = ?')
    .bind(p['RtnCode'] ?? '', msg ?? p['RtnMsg'] ?? '', nowIso(), tradeNo).run()
}

/** POST /api/ecpay/notify（ReturnURL）——綠界伺服器來的：驗 CheckMacValue，不驗 Origin；成功回「1|OK」 */
export async function handleEcpayNotify(request: Request, env: Env): Promise<Response> {
  const err = envError(env)
  if (err) {
    console.error('[ecpay] notify 環境設定不全，無法驗證通知', { err })
    return new Response(`0|${err}`, { status: 500 })
  }
  const p = await formParams(request)
  if (!(await verifyCheckMac(p, env.ECPAY_HASH_KEY!, env.ECPAY_HASH_IV!))) {
    logFailure('notify', 'CheckMacValue 驗證失敗（金鑰不符或非綠界來源）', p)
    return new Response('0|CheckMacValue mismatch', { status: 400 })
  }
  const order = await getOrder(env.DB!, p['MerchantTradeNo'] ?? '')
  if (!order) {
    logFailure('notify', '查無此訂單', p)
    return new Response('0|order not found', { status: 404 })
  }
  if (p['RtnCode'] !== '1') {
    await noteFailure(env.DB!, order.trade_no, p)
    return new Response('1|OK')
  }
  if (Number(p['TradeAmt']) !== order.amount) {
    logFailure('notify', '金額與訂單不符，拒絕入帳', p, { expected: order.amount })
    return new Response('0|amount mismatch', { status: 400 })
  }
  // 官方規範：模擬付款通知（SimulatePaid=1）非實際付款，正式環境不得變更訂單狀態
  if (p['SimulatePaid'] === '1' && env.ECPAY_ENV === 'prod') {
    await noteFailure(env.DB!, order.trade_no, p, '模擬付款通知（正式環境不入帳）')
    return new Response('1|OK')
  }
  await markPaid(env.DB!, order, p)
  return new Response('1|OK')
}

/** POST /api/ecpay/result（OrderResultURL）——使用者瀏覽器帶結果回站，303 導回首頁 */
export async function handleEcpayResult(request: Request, env: Env): Promise<Response> {
  const back = (q: string) => new Response(null, { status: 303, headers: { Location: `/?${q}` } })
  const err = envError(env)
  if (err) {
    console.error('[ecpay] result 環境設定不全', { err })
    return back('paid=err')
  }
  const p = await formParams(request)
  if (!(await verifyCheckMac(p, env.ECPAY_HASH_KEY!, env.ECPAY_HASH_IV!))) {
    logFailure('result', 'CheckMacValue 驗證失敗', p)
    return back('paid=err')
  }
  const order = await getOrder(env.DB!, p['MerchantTradeNo'] ?? '')
  if (!order) {
    logFailure('result', '查無此訂單', p)
    return back('paid=err')
  }
  if (p['RtnCode'] !== '1') return back('paid=0')
  if (Number(p['TradeAmt']) !== order.amount) {
    logFailure('result', '付款成功但金額與訂單不符，未入帳', p, { expected: order.amount })
    return back('paid=err')
  }
  if (p['SimulatePaid'] === '1' && env.ECPAY_ENV === 'prod') return back('paid=0')
  // 伺服器通知可能比瀏覽器回導晚到：這裡也入帳（冪等），使用者一回站就看得到解鎖
  await markPaid(env.DB!, order, p)
  return back('paid=1')
}
