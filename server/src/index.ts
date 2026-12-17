// ═══════════ Cloudflare Worker 入口（靜態網頁版 ＋ API 路由） ═══════════
// Flutter 網頁版由 assets（wrangler.jsonc → ../build/web）直接出；
// 只有 run_worker_first 名單裡的路徑（首頁、/api/*、/admin）會進到這裡。

import { handleAdminOrders, handleAdminPage, handleAdminRefund } from './admin.ts'
import {
  handleAccountDelete, handleEmailStart, handleEmailVerify, handleForgot, handleGoogleCallback,
  handleGoogleIdToken, handleGoogleStart, handleLogin, handleLogout, handleMe, handleReset,
} from './auth.ts'
import { handleEcpayNotify, handleEcpayResult, handleOrderCreate } from './ecpay.ts'
import { handlePlayClaim } from './play.ts'
import { handleProgressDelete, handleProgressGet, handleProgressPut } from './progress.ts'
import { handleRefundRequest } from './refund.ts'
import { NOOP_CTX, type Ctx, type Env } from './util.ts'

type Handler = () => Promise<Response> | Response

/** 正式網址（Kevin 2026-12-17 購入並綁定） */
const SITE_ORIGIN = 'https://penguinplaypark.com'

/**
 * 舊網址（penguin-learn.<帳號>.workers.dev）的頁面轉到正式網址，保留路徑與參數。
 * /api/* 不轉：綠界付款通知是伺服器 POST，轉址會讓舊訂單漏入帳。
 * 部署預覽網址（<版本>-penguin-learn.…）也不轉，留著測試用。
 */
function oldSiteRedirect(url: URL): Response | null {
  if (!/^penguin-learn\.[^.]+\.workers\.dev$/.test(url.hostname) || url.pathname.startsWith('/api/')) return null
  return new Response(null, { status: 301, headers: { Location: `${SITE_ORIGIN}${url.pathname}${url.search}` } })
}

export default {
  async fetch(request: Request, env: Env, ctx: Ctx = NOOP_CTX): Promise<Response> {
    const url = new URL(request.url)
    const moved = oldSiteRedirect(url)
    if (moved) return moved
    const { pathname } = url
    if (env.ASSETS && (pathname === '/' || pathname === '/index.html')) return env.ASSETS.fetch(request)
    const routes: Record<string, Record<string, Handler>> = {
      '/api/me': { GET: () => handleMe(request, env) },
      '/api/auth/email/start': { POST: () => handleEmailStart(request, env, ctx) },
      '/api/auth/email/verify': { POST: () => handleEmailVerify(request, env) },
      '/api/auth/login': { POST: () => handleLogin(request, env) },
      '/api/auth/logout': { POST: () => handleLogout(request, env) },
      '/api/auth/forgot': { POST: () => handleForgot(request, env, ctx) },
      '/api/auth/reset': { POST: () => handleReset(request, env) },
      '/api/auth/google': { GET: () => handleGoogleStart(request, env) },
      '/api/auth/google/callback': { GET: () => handleGoogleCallback(request, env) },
      '/api/auth/google/idtoken': { POST: () => handleGoogleIdToken(request, env) },
      '/api/account/delete': { POST: () => handleAccountDelete(request, env) },
      '/api/refund/request': { POST: () => handleRefundRequest(request, env, ctx) },
      '/api/order': { POST: () => handleOrderCreate(request, env) },
      '/api/ecpay/notify': { POST: () => handleEcpayNotify(request, env) },
      '/api/ecpay/result': { POST: () => handleEcpayResult(request, env) },
      '/api/progress': {
        GET: () => handleProgressGet(request, env),
        PUT: () => handleProgressPut(request, env),
        DELETE: () => handleProgressDelete(request, env),
      },
      '/api/play/claim': { POST: () => handlePlayClaim(request, env) },
      '/api/admin/orders': { GET: () => handleAdminOrders(request, env) },
      '/api/admin/refund': { POST: () => handleAdminRefund(request, env, ctx) },
      '/admin': { GET: () => handleAdminPage(request, env) },
    }
    const route = routes[pathname]
    if (!route) return new Response('Not Found', { status: 404 })
    const handler = route[request.method]
    if (!handler) return new Response('Method Not Allowed', { status: 405 })
    try {
      return await handler()
    } catch (err) {
      console.error('[worker] 未預期錯誤', { pathname, error: String(err) })
      return new Response(JSON.stringify({ error: '伺服器發生錯誤，請稍後再試' }), {
        status: 500, headers: { 'Content-Type': 'application/json; charset=utf-8' },
      })
    }
  },
}
