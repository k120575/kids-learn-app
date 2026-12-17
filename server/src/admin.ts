// ═══════════ 管理：訂單列表＋一鍵退款（退款成功即自動撤銷解鎖） ═══════════
// 權限：users.is_admin = 1（只能手動下 SQL 設）。非管理員一律 404，不透露端點存在。
//
// 退款依綠界「全方位金流 → 信用卡請退款功能」文件（https://developers.ecpay.com.tw/2885/，2026-12-03 查證）：
//   1. 先呼叫「信用卡單筆明細查詢」(CreditDetail/QueryTrade/V2) 取得交易狀態
//   2. 依狀態決定動作：已授權→N（放棄）；要關帳→E（取消）再 N（放棄）；已關帳→R（退刷）；操作取消→N
//   3. 呼叫 CreditDetail/DoAction，RtnCode=1 為成功
// 文件注意事項：綠界帳戶餘額低於退款金額會失敗；開啟每日自動關帳時 20:15–20:30 勿呼叫。
// ⚠️ 尚未對真實綠界環境驗證過（測試商店無法提供實際授權）；個人賣家能否使用此 API 文件未載明。
//    API 不可用時走「手動模式」：先在綠界廠商後台退款，再用 manual=true 只撤銷解鎖。

import { currentUser } from './auth.ts'
import { checkMacValue, ecpayBase, getOrder, type OrderRow } from './ecpay.ts'
import { notifyRefunded } from './refund.ts'
import { json, nowIso, readJson, str, writeAllowed, type Ctx, type D1Db, type Env } from './util.ts'

const notFound = () => new Response('Not Found', { status: 404 })

async function adminUser(request: Request, env: Env) {
  const u = await currentUser(request, env)
  return u && u.is_admin === 1 ? u : null
}

async function audit(db: D1Db, adminId: string, action: string, target: string, detail: string): Promise<void> {
  await db.prepare('INSERT INTO admin_audit (admin_id, action, target, detail, created_at) VALUES (?, ?, ?, ?, ?)')
    .bind(adminId, action, target, detail, nowIso()).run()
}

/** GET /api/admin/orders — 最近 200 筆訂單（含買家 email），待退款的排最前面 */
export async function handleAdminOrders(request: Request, env: Env): Promise<Response> {
  const admin = await adminUser(request, env)
  if (!admin) return notFound()
  const rows = await env.DB!.prepare(
    'SELECT o.trade_no, o.amount, o.status, o.payment_type, o.ecpay_trade_no, o.simulate_paid, ' +
    'o.rtn_code, o.rtn_msg, o.paid_at, o.refunded_at, o.created_at, u.email ' +
    'FROM orders o LEFT JOIN users u ON u.id = o.user_id ' +
    "ORDER BY (o.status = 'refund_requested') DESC, o.created_at DESC LIMIT 200").all()
  return json(200, { orders: rows.results })
}

// ───────────────────────── 綠界退款 ─────────────────────────

async function ecpayPost(env: Env, path: string, params: Record<string, string>): Promise<string> {
  const body = { ...params }
  body['CheckMacValue'] = await checkMacValue(body, env.ECPAY_HASH_KEY!, env.ECPAY_HASH_IV!)
  const res = await fetch(`${ecpayBase(env)}${path}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams(body),
  })
  const text = await res.text()
  if (!res.ok) throw new Error(`綠界回應 HTTP ${res.status}：${text.slice(0, 200)}`)
  return text
}

interface CloseEntry { status?: string; amount?: string | number }
interface QueryResult { RtnMsg?: string; RtnValue?: { status?: string; close_data?: CloseEntry[] } | '' }

/** 查詢交易狀態 → 回傳要送的 DoAction 動作序列 */
export async function refundActions(env: Env, order: OrderRow): Promise<string[]> {
  const text = await ecpayPost(env, '/CreditDetail/QueryTrade/V2', {
    MerchantID: env.ECPAY_MERCHANT_ID!,
    CreditRefundId: order.gwsr!,
    CreditAmount: String(order.amount),
    CreditCheckCode: env.ECPAY_CREDIT_CHECK_CODE!,
  })
  let data: QueryResult
  try { data = JSON.parse(text) as QueryResult } catch { throw new Error(`綠界查詢回應無法解析：${text.slice(0, 200)}`) }
  if (!data.RtnValue) throw new Error(`綠界查詢失敗：${data.RtnMsg || '無回傳資料'}`)
  // 文件：以 close_data 中「最後一筆金額為正」的資料狀態為準；沒有關帳資料則看整筆狀態
  const positive = (data.RtnValue.close_data ?? []).filter(c => Number(c.amount) > 0)
  const status = positive.length > 0 ? positive[positive.length - 1]!.status : data.RtnValue.status
  switch (status) {
    case '已授權': return ['N']
    case '要關帳': return ['E', 'N']
    case '已關帳': return ['R']
    case '操作取消': return ['N']
    default: throw new Error(`交易狀態「${status ?? '未知'}」無法退款（可能已取消或已退款）`)
  }
}

/** DoAction 回應文件未給範例（宣告為 text/html）：JSON 與 key=value 兩種格式都接 */
function parseRtn(text: string): { code: string; msg: string } {
  try {
    const j = JSON.parse(text) as Record<string, unknown>
    return { code: String(j['RtnCode'] ?? ''), msg: String(j['RtnMsg'] ?? '') }
  } catch {
    const q = new URLSearchParams(text.trim())
    return { code: q.get('RtnCode') ?? '', msg: q.get('RtnMsg') ?? text.slice(0, 200) }
  }
}

async function doAction(env: Env, order: OrderRow, action: string): Promise<void> {
  const text = await ecpayPost(env, '/CreditDetail/DoAction', {
    MerchantID: env.ECPAY_MERCHANT_ID!,
    MerchantTradeNo: order.trade_no,
    TradeNo: order.ecpay_trade_no!,
    Action: action,
    TotalAmount: String(order.amount),
  })
  const r = parseRtn(text)
  if (r.code !== '1') throw new Error(`綠界 DoAction(${action}) 失敗：${r.msg || text.slice(0, 200)}`)
}

/** 訂單標記已退款＋撤銷解鎖（同一交易內） */
async function markRefunded(db: D1Db, order: OrderRow): Promise<void> {
  const now = nowIso()
  await db.batch([
    db.prepare('UPDATE orders SET status = ?, refunded_at = ?, updated_at = ? WHERE trade_no = ?')
      .bind('refunded', now, now, order.trade_no),
    db.prepare('UPDATE entitlements SET revoked_at = ? WHERE source = ? AND ref = ? AND revoked_at IS NULL')
      .bind(now, 'ecpay', order.trade_no),
  ])
}

/**
 * POST /api/admin/refund — { tradeNo, manual? }
 * 一般：呼叫綠界退款，成功後訂單標記已退款並撤銷解鎖。
 * manual=true：不呼叫綠界（已在綠界後台退過款），只做標記與撤銷。
 */
export async function handleAdminRefund(request: Request, env: Env, ctx: Ctx): Promise<Response> {
  const admin = await adminUser(request, env)
  if (!admin) return notFound()
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  const body = await readJson(request)
  const tradeNo = body ? str(body['tradeNo']) : ''
  const manual = body?.['manual'] === true
  const order = tradeNo ? await getOrder(env.DB!, tradeNo) : null
  if (!order) return json(404, { error: '查無此訂單' })
  if (order.status === 'refunded') return json(409, { error: '這筆訂單已經退款過了' })
  if (order.status !== 'paid' && order.status !== 'refund_requested') return json(409, { error: '這筆訂單尚未付款，無法退款' })

  // 測試環境的模擬付款沒有真的扣款，不需要也無法向綠界退款
  const skipEcpay = manual || order.simulate_paid === 1
  let actions: string[] = []
  if (!skipEcpay) {
    if (!env.ECPAY_MERCHANT_ID || !env.ECPAY_HASH_KEY || !env.ECPAY_HASH_IV) {
      return json(500, { error: '伺服器未設定綠界金流參數' })
    }
    if (!env.ECPAY_CREDIT_CHECK_CODE || !order.gwsr || !order.ecpay_trade_no) {
      return json(409, {
        error: '缺少自動退款所需資料（商家檢查碼或授權單號）。請先在綠界廠商後台退款，再按「已在綠界退完」。',
        needManual: true,
      })
    }
    try {
      actions = await refundActions(env, order)
      for (const a of actions) await doAction(env, order, a)
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err)
      console.error('[admin] 退款失敗', { tradeNo, error: msg })
      await audit(env.DB!, admin.id, 'refund_failed', tradeNo, msg)
      return json(502, { error: msg, needManual: true })
    }
  }
  await markRefunded(env.DB!, order)
  const mode = manual ? 'manual' : order.simulate_paid === 1 ? 'simulated' : `ecpay:${actions.join('+')}`
  await audit(env.DB!, admin.id, 'refund', tradeNo, mode)
  ctx.waitUntil(notifyRefunded(env, order))
  return json(200, { ok: true, mode })
}

// ───────────────────────── 管理頁（單一 HTML，由 Worker 直接回） ─────────────────────────

const ADMIN_HTML = `<!doctype html>
<html lang="zh-Hant"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex"><title>訂單管理</title>
<style>
body{font-family:system-ui,sans-serif;margin:24px;color:#222}
table{border-collapse:collapse;width:100%;font-size:14px}
th,td{border-bottom:1px solid #ddd;padding:8px;text-align:left;white-space:nowrap}
button{padding:4px 10px;margin-right:6px;cursor:pointer}
.paid{color:#1b7f3b}.refunded{color:#b3261e}.pending{color:#888}.refund_requested{color:#b45f06;font-weight:bold}
tr.todo{background:#fff4e0}
#msg{margin:12px 0;min-height:1.5em;color:#b3261e}
</style></head><body>
<h1>訂單管理</h1><p id="todo"></p><div id="msg"></div>
<table><thead><tr><th>建立時間</th><th>訂單編號</th><th>Email</th><th>金額</th><th>狀態</th><th>付款時間</th><th>操作</th></tr></thead>
<tbody id="rows"></tbody></table>
<script>
const msg = document.getElementById('msg'), rows = document.getElementById('rows');
const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const label = {pending:'未付款',paid:'已付款',refund_requested:'待退款',refunded:'已退款'};
const time = s => s ? new Date(s).toLocaleString('zh-TW',{timeZone:'Asia/Taipei',hour12:false,year:'numeric',month:'2-digit',day:'2-digit',hour:'2-digit',minute:'2-digit'}) : '';
async function load() {
  const r = await fetch('/api/admin/orders');
  if (!r.ok) { msg.textContent = '沒有權限，或尚未登入管理員帳號。'; return; }
  const { orders } = await r.json();
  const todo = orders.filter(o => o.status === 'refund_requested').length;
  document.getElementById('todo').textContent = todo ? '有 ' + todo + ' 筆待退款：先到綠界後台「信用卡收單 → 交易查詢/退刷」退刷，再回來按「已在綠界退完」。' : '目前沒有待退款。';
  rows.innerHTML = orders.map(o => '<tr' + (o.status === 'refund_requested' ? ' class="todo"' : '') + '><td>' + esc(time(o.created_at)) + '</td><td>' + esc(o.trade_no) +
    (o.simulate_paid ? '（模擬）' : '') + (o.ecpay_trade_no ? '<br><small>綠界 ' + esc(o.ecpay_trade_no) + '</small>' : '') + '</td><td>' + esc(o.email || '（帳號已刪除）') + '</td><td>' + esc(o.amount) +
    '</td><td class="' + esc(o.status) + '">' + esc(label[o.status] || o.status) + '</td><td>' + esc(time(o.paid_at)) + '</td><td>' +
    (o.status === 'paid' || o.status === 'refund_requested' ? '<button data-no="' + esc(o.trade_no) + '" data-manual="1">已在綠界退完</button><button data-no="' + esc(o.trade_no) + '">自動向綠界退款</button>' : '') +
    '</td></tr>').join('');
}
rows.addEventListener('click', async e => {
  const b = e.target.closest('button'); if (!b) return;
  const manual = b.dataset.manual === '1';
  if (!confirm(manual ? '確定已在綠界後台退刷完成？訂單會標為已退款、撤銷解鎖，並寄信通知買家。' : '確定向綠界退款並撤銷解鎖？')) return;
  b.disabled = true; msg.textContent = '處理中…';
  const r = await fetch('/api/admin/refund', { method: 'POST', headers: {'Content-Type':'application/json'},
    body: JSON.stringify({ tradeNo: b.dataset.no, manual }) });
  const j = await r.json().catch(() => ({}));
  msg.textContent = r.ok ? '完成（' + j.mode + '）' : '失敗：' + (j.error || r.status);
  load();
});
load();
</script></body></html>`

/** GET /admin — 管理頁外殼（資料由 /api/admin/* 把關；頁面本身不含任何資料） */
export async function handleAdminPage(request: Request, env: Env): Promise<Response> {
  if (!env.DB || !(await adminUser(request, env))) return notFound()
  return new Response(ADMIN_HTML, {
    headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store', 'X-Robots-Tag': 'noindex' },
  })
}
