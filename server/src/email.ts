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
