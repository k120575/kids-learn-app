// 測試工具：用 Node 內建 SQLite 實作 D1 介面（跑真的 schema.sql，SQL 寫錯測得出來）、假 fetch。
import { readFileSync } from 'node:fs'
import { DatabaseSync } from 'node:sqlite'

import worker from '../src/index.ts'
import type { D1Db, D1Stmt, Env } from '../src/util.ts'

export const KEY = 'pwFHCqoQZGmho4w6'
export const IV = 'EkRm7iFT261dpevs'
export const ORIGIN = 'https://kids.example'

class Stmt implements D1Stmt {
  db: DatabaseSync; sql: string; args: unknown[]
  constructor(db: DatabaseSync, sql: string, args: unknown[] = []) {
    this.db = db; this.sql = sql; this.args = args
  }
  bind(...values: unknown[]): D1Stmt { return new Stmt(this.db, this.sql, values) }
  async first<T>(): Promise<T | null> {
    return (this.db.prepare(this.sql).get(...(this.args as never[])) as T | undefined) ?? null
  }
  async run(): Promise<unknown> { return this.db.prepare(this.sql).run(...(this.args as never[])) }
  async all<T>(): Promise<{ results: T[] }> {
    return { results: this.db.prepare(this.sql).all(...(this.args as never[])) as T[] }
  }
}

export function makeDb(): D1Db & { raw: DatabaseSync } {
  const raw = new DatabaseSync(':memory:')
  raw.exec(readFileSync(new URL('../schema.sql', import.meta.url), 'utf8'))
  return {
    raw,
    prepare: (sql: string) => new Stmt(raw, sql),
    async batch(statements: D1Stmt[]) {
      raw.exec('BEGIN')
      try {
        for (const s of statements) await s.run()
        raw.exec('COMMIT')
      } catch (e) {
        raw.exec('ROLLBACK')
        throw e
      }
    },
  }
}

export function makeEnv(over: Partial<Env> = {}): Env & { DB: ReturnType<typeof makeDb> } {
  return {
    DB: makeDb(),
    GOOGLE_CLIENT_ID: 'client-id.apps.googleusercontent.com',
    GOOGLE_CLIENT_SECRET: 'secret',
    ECPAY_MERCHANT_ID: '3002607', ECPAY_HASH_KEY: KEY, ECPAY_HASH_IV: IV,
    DEV_SHOW_CODE: '1',
    PLAY_PACKAGE_NAME: 'com.kevin.kids_learn_app',
    ...over,
  } as Env & { DB: ReturnType<typeof makeDb> }
}

export interface CallOpts {
  method?: string; json?: unknown; form?: Record<string, string>
  cookie?: string; bearer?: string; origin?: string | null; app?: boolean
}

/** 打一次 Worker。預設帶同源 Origin（模擬本站頁面）。 */
export async function call(env: Env, path: string, o: CallOpts = {}): Promise<Response> {
  const headers = new Headers()
  const origin = o.origin === undefined ? ORIGIN : o.origin
  if (origin) headers.set('Origin', origin)
  if (o.cookie) headers.set('Cookie', o.cookie)
  if (o.bearer) headers.set('Authorization', `Bearer ${o.bearer}`)
  if (o.app) headers.set('X-Client', 'app')
  let body: BodyInit | undefined
  if (o.json !== undefined) { headers.set('Content-Type', 'application/json'); body = JSON.stringify(o.json) }
  if (o.form) body = new URLSearchParams(o.form)
  const method = o.method ?? (body ? 'POST' : 'GET')
  return worker.fetch(new Request(`${ORIGIN}${path}`, { method, headers, body }), env)
}

/** 從回應取出 sid cookie（"sid=xxx" 形式，可直接當下一次請求的 Cookie） */
export function sidOf(res: Response): string {
  for (const c of res.headers.getSetCookie()) {
    if (c.startsWith('sid=')) return c.split(';')[0]!
  }
  throw new Error('回應沒有 sid cookie')
}

/** Email 註冊並回傳 session cookie */
export async function registerEmail(env: Env, email: string, password = 'password123'): Promise<string> {
  const start = await call(env, '/api/auth/email/start', { json: { email, password } })
  const { devCode } = await start.json() as { devCode: string }
  const verify = await call(env, '/api/auth/email/verify', { json: { email, code: devCode } })
  if (verify.status !== 200) throw new Error(`註冊失敗 ${verify.status}`)
  return sidOf(verify)
}

type FetchMock = (url: string, init?: RequestInit) => Response | Promise<Response>

/** 暫時換掉全域 fetch；回傳還原函式與呼叫紀錄 */
export function mockFetch(handler: FetchMock): { restore(): void; calls: { url: string; body: string }[] } {
  const original = globalThis.fetch
  const calls: { url: string; body: string }[] = []
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input instanceof Request ? input.url : input)
    calls.push({ url, body: init?.body ? String(init.body) : '' })
    return handler(url, init)
  }) as typeof fetch
  return { restore: () => { globalThis.fetch = original }, calls }
}
