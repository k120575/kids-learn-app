// ═══════════ 家長自助退款：付款後 7 天內可申請 ═══════════
// 流程：家長在設定頁按「申請退款」→ 立刻撤銷解鎖、訂單改為 refund_requested（待退款）並通知管理員
//       → 管理員到綠界後台退刷 → 在 /admin 按「已在綠界退完」→ 訂單 refunded、寄完成信給家長。
// 每個帳號限自助申請一次（避免買→退→買反覆佔用人工），之後要退請來信。
// 申請紀錄寫在 admin_audit（action='refund_request'，admin_id＝申請人的 user id），不另加欄位。

import { currentUser, type UserRow } from './auth.ts'
import type { OrderRow } from './ecpay.ts'
import { refundDoneEmailHtml, refundRequestAdminEmailHtml, refundRequestEmailHtml, sendEmail } from './email.ts'
import { json, nowIso, writeAllowed, type Ctx, type D1Db, type Env } from './util.ts'

export const REFUND_DAYS = 7
/** 對外公開的客服信箱（Kevin 2026-12-17 指定）。App 端同值：lib/content/support_info.dart */
export const CONTACT_EMAIL = 'k120575@gmail.com'

const TAIPEI_MS = 8 * 3600_000
const DAY_MS = 86400_000

/** 退款期限（epoch ms，不含）：付款日不算，算到第 7 天的台灣時間午夜。 */
export function refundDeadline(paidAt: string): number {
  const paidDay = Math.floor((Date.parse(paidAt) + TAIPEI_MS) / DAY_MS)
  return (paidDay + REFUND_DAYS + 1) * DAY_MS - TAIPEI_MS
}

/** 期限的最後一天，台灣日期 YYYY-MM-DD（顯示用） */
function lastDay(paidAt: string): string {
  return new Date(refundDeadline(paidAt) - 1 + TAIPEI_MS).toISOString().slice(0, 10)
}

export type RefundState =
  | { state: 'available'; until: string; amount: number }
  | { state: 'requested'; amount: number }

async function latestOrder(db: D1Db, userId: string): Promise<OrderRow | null> {
  return db.prepare(
    "SELECT * FROM orders WHERE user_id = ? AND status IN ('paid', 'refund_requested') ORDER BY paid_at DESC LIMIT 1")
    .bind(userId).first<OrderRow>()
}

async function usedSelfRefund(db: D1Db, userId: string): Promise<boolean> {
  return await db.prepare("SELECT 1 AS x FROM admin_audit WHERE admin_id = ? AND action = 'refund_request' LIMIT 1")
    .bind(userId).first() !== null
}

/** /api/me 用：這個帳號現在能不能自助退款，或退款是否處理中；都不是回 null。 */
export async function refundState(env: Env, user: UserRow): Promise<RefundState | null> {
  const order = await latestOrder(env.DB!, user.id)
  if (!order) return null
  if (order.status === 'refund_requested') return { state: 'requested', amount: order.amount }
  if (!order.paid_at || Date.now() >= refundDeadline(order.paid_at)) return null
  if (await usedSelfRefund(env.DB!, user.id)) return null
  return { state: 'available', until: lastDay(order.paid_at), amount: order.amount }
}

/** POST /api/refund/request — 需登入；對自己最近一筆已付款訂單申請退款 */
export async function handleRefundRequest(request: Request, env: Env, ctx: Ctx): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  if (!env.DB) return json(500, { error: '伺服器未綁定 D1 資料庫' })
  const db = env.DB
  const user = await currentUser(request, env)
  if (!user) return json(401, { error: '請先登入' })
  const order = await latestOrder(db, user.id)
  if (!order) return json(404, { error: '這個帳號沒有可以退款的購買紀錄' })
  // 重複按（或兩個分頁）：已經申請過就當作成功，不重複寄信
  if (order.status === 'refund_requested') return json(200, { ok: true })
  if (!order.paid_at || Date.now() >= refundDeadline(order.paid_at)) {
    return json(409, { error: `已超過付款後 ${REFUND_DAYS} 天的退款期限。有問題請來信 ${CONTACT_EMAIL}` })
  }
  if (await usedSelfRefund(db, user.id)) {
    return json(409, { error: `每個帳號限自助退款一次，請來信 ${CONTACT_EMAIL} 由我們協助` })
  }

  const now = nowIso()
  await db.batch([
    // 先寫紀錄、再改狀態：訂單已不是 paid（同時按兩次）時不會多寫一筆
    db.prepare(
      'INSERT INTO admin_audit (admin_id, action, target, detail, created_at) ' +
      "SELECT ?, 'refund_request', trade_no, 'self', ? FROM orders WHERE trade_no = ? AND status = 'paid'")
      .bind(user.id, now, order.trade_no),
    db.prepare("UPDATE orders SET status = 'refund_requested', updated_at = ? WHERE trade_no = ? AND status = 'paid'")
      .bind(now, order.trade_no),
    db.prepare("UPDATE entitlements SET revoked_at = ? WHERE source = 'ecpay' AND ref = ? AND revoked_at IS NULL")
      .bind(now, order.trade_no),
  ])
  ctx.waitUntil(notifyRequested(env, user.email, order, new URL(request.url).origin))
  return json(200, { ok: true })
}

async function notifyRequested(env: Env, buyer: string, order: OrderRow, origin: string): Promise<void> {
  await sendEmail(env, buyer, '寶貝學習樂園｜已收到退款申請',
    refundRequestEmailHtml(order.trade_no, order.amount, CONTACT_EMAIL))
  const admins = await env.DB!.prepare('SELECT email FROM users WHERE is_admin = 1').all<{ email: string }>()
  for (const a of admins.results) {
    await sendEmail(env, a.email, `【待退款】NT$${order.amount} 訂單 ${order.trade_no}`,
      refundRequestAdminEmailHtml(order.trade_no, order.ecpay_trade_no ?? '', order.amount, buyer, `${origin}/admin`))
  }
}

/** 退款完成後通知家長。帳號已刪除就沒有信箱可寄。 */
export async function notifyRefunded(env: Env, order: OrderRow): Promise<void> {
  if (!order.user_id) return
  const u = await env.DB!.prepare('SELECT email FROM users WHERE id = ?').bind(order.user_id).first<{ email: string }>()
  if (!u) return
  await sendEmail(env, u.email, '寶貝學習樂園｜退款已完成',
    refundDoneEmailHtml(order.trade_no, order.amount, CONTACT_EMAIL))
}
