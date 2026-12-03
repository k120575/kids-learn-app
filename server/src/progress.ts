// ═══════════ 遊戲進度同步：每個帳號存一份快照 ═══════════
// 合併邏輯（取 max 防退步）在 App 端的 SyncService；伺服器只存「最新一份」整包 JSON。
// App（Android）與網頁版登入同一個帳號，讀寫的就是同一份。

import { currentUser } from './auth.ts'
import { json, nowIso, readJson, writeAllowed, type Env } from './util.ts'

/** 快照上限（字元）。一般家庭數個孩子的進度遠低於此，防塞爆資料庫 */
const MAX_SNAPSHOT_CHARS = 1_000_000

/** GET /api/progress — 回 { snapshot } ；尚無資料時 snapshot 為 null */
export async function handleProgressGet(request: Request, env: Env): Promise<Response> {
  if (!env.DB) return json(500, { error: '伺服器未綁定 D1 資料庫' })
  const user = await currentUser(request, env)
  if (!user) return json(401, { error: '請先登入' })
  const row = await env.DB.prepare('SELECT snapshot, updated_at FROM progress WHERE user_id = ?')
    .bind(user.id).first<{ snapshot: string; updated_at: string }>()
  if (!row) return json(200, { snapshot: null })
  return json(200, { snapshot: JSON.parse(row.snapshot) as unknown, updatedAt: row.updated_at })
}

/** PUT /api/progress — { snapshot }：整包覆蓋 */
export async function handleProgressPut(request: Request, env: Env): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  if (!env.DB) return json(500, { error: '伺服器未綁定 D1 資料庫' })
  const user = await currentUser(request, env)
  if (!user) return json(401, { error: '請先登入' })
  const body = await readJson(request)
  const snapshot = body?.['snapshot']
  if (!snapshot || typeof snapshot !== 'object' || Array.isArray(snapshot)) {
    return json(400, { error: '缺少進度資料（snapshot）' })
  }
  const text = JSON.stringify(snapshot)
  if (text.length > MAX_SNAPSHOT_CHARS) return json(413, { error: '進度資料過大' })
  const now = nowIso()
  await env.DB.prepare(
    'INSERT INTO progress (user_id, snapshot, updated_at) VALUES (?, ?, ?) ' +
    'ON CONFLICT(user_id) DO UPDATE SET snapshot = excluded.snapshot, updated_at = excluded.updated_at')
    .bind(user.id, text, now).run()
  return json(200, { ok: true, updatedAt: now })
}

/** DELETE /api/progress — 刪除雲端進度（隱私政策承諾的「刪除已同步的進度」） */
export async function handleProgressDelete(request: Request, env: Env): Promise<Response> {
  if (!writeAllowed(request)) return json(403, { error: '僅接受本站頁面的請求' })
  if (!env.DB) return json(500, { error: '伺服器未綁定 D1 資料庫' })
  const user = await currentUser(request, env)
  if (!user) return json(401, { error: '請先登入' })
  await env.DB.prepare('DELETE FROM progress WHERE user_id = ?').bind(user.id).run()
  return json(200, { ok: true })
}
