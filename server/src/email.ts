// ═══════════ 交易信寄送（Resend） ═══════════
// 需驗證自有網域後才能寄給任意收件人；網域驗證前 MAIL_FROM 未設 → 用 onboarding@resend.dev，
// 只能寄到 Resend 帳號本人信箱（開發測試用）。
// 寄信失敗對使用者是靜默的，所以失敗一律寫 console.error 進 Workers Logs。

import { maskEmail, type Env } from './util.ts'

const DEFAULT_FROM = '寶貝學習樂園 <onboarding@resend.dev>'

export async function sendEmail(env: Env, to: string, subject: string, html: string): Promise<boolean> {
  const from = env.MAIL_FROM || DEFAULT_FROM
  if (/[＜＞]/.test(from)) {
    console.error('[email] MAIL_FROM 含全形角括號＜＞，Resend 會拒收——請改半形 <>', { from })
  }
  if (!env.RESEND_API_KEY) {
    console.error('[email] 未設定 RESEND_API_KEY，信件未寄出', { to: maskEmail(to), subject })
    return false
  }
  try {
    const res = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: { 'Authorization': `Bearer ${env.RESEND_API_KEY}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ from, to: [to], subject, html }),
    })
    if (!res.ok) {
      const detail = await res.text().catch(() => '')
      console.error('[email] Resend 拒絕寄送', {
        status: res.status, from, to: maskEmail(to), subject, detail: detail.slice(0, 500),
      })
      return false
    }
    return true
  } catch (err) {
    console.error('[email] Resend 呼叫失敗', { from, to: maskEmail(to), subject, error: String(err) })
    return false
  }
}

export function codeEmailHtml(code: string, purpose: 'register' | 'reset', minutes: number): string {
  const what = purpose === 'register' ? '完成註冊' : '重設密碼'
  return `
  <div style="font-family:sans-serif;max-width:480px;margin:0 auto;color:#2b2b2b">
    <h2 style="color:#1976D2">寶貝學習樂園</h2>
    <p>你的驗證碼如下，請在 ${minutes} 分鐘內輸入以${what}：</p>
    <p style="font-size:32px;font-weight:bold;letter-spacing:6px;margin:16px 0">${code}</p>
    <p style="color:#777;font-size:12px;margin-top:24px">若這不是你發起的操作，請忽略本信，帳號不會有任何變動。</p>
  </div>`
}

// ───────── 退款通知 ─────────

const esc = (s: string): string =>
  s.replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]!))

function letter(paragraphs: string[], footer: string): string {
  return `
  <div style="font-family:sans-serif;max-width:480px;margin:0 auto;color:#2b2b2b">
    <h2 style="color:#1976D2">寶貝學習樂園</h2>
    ${paragraphs.map(p => `<p>${p}</p>`).join('\n    ')}
    <p style="color:#777;font-size:12px;margin-top:24px">${footer}</p>
  </div>`
}

const askUs = (contact: string) => `有問題請來信 ${esc(contact)}（本信由系統寄出，請勿直接回覆）。`

export function refundRequestEmailHtml(tradeNo: string, amount: number, contact: string): string {
  return letter([
    '我們已收到你的退款申請，完整版已先停用，孩子的進度和星星都會保留。',
    `訂單編號：${esc(tradeNo)}<br>退款金額：NT$${amount}`,
    '款項會退回原本付款的信用卡，退款完成後會再寄信通知你。',
  ], askUs(contact))
}

export function refundDoneEmailHtml(tradeNo: string, amount: number, contact: string): string {
  return letter([
    '你的退款已經處理完成。',
    `訂單編號：${esc(tradeNo)}<br>退款金額：NT$${amount}`,
    '款項會退回原本付款的信用卡，實際入帳時間依發卡銀行為準。',
  ], askUs(contact))
}

export function refundRequestAdminEmailHtml(
  tradeNo: string, ecpayTradeNo: string, amount: number, buyer: string, adminUrl: string,
): string {
  return letter([
    '有一筆新的退款申請，解鎖已自動撤銷。',
    `訂單編號：${esc(tradeNo)}<br>綠界交易編號：${esc(ecpayTradeNo)}<br>金額：NT$${amount}<br>買家：${esc(buyer)}`,
    '1. 到綠界廠商後台「信用卡收單 → 交易查詢/退刷」完成退刷。',
    `2. 回 <a href="${esc(adminUrl)}">管理頁</a> 按「已在綠界退完」，系統會寄信通知買家。`,
  ], '這封信只寄給管理員。')
}
