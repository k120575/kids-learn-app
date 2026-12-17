import assert from 'node:assert/strict'
import { describe, it } from 'node:test'

import { call, makeEnv, registerEmail } from './helpers.ts'

const entitled = async (env: ReturnType<typeof makeEnv>, cookie: string): Promise<boolean> =>
  (await (await call(env, '/api/me', { cookie })).json() as { entitled: boolean }).entitled

describe('VIP 名單（VIP_EMAILS）', () => {
  it('名單內的信箱視為已購買，也不能再下單；移出名單就恢復上鎖', async () => {
    const env = makeEnv({ VIP_EMAILS: 'other@b.co, Mom@Example.com' })
    const cookie = await registerEmail(env, 'mom@example.com')
    assert.equal(await entitled(env, cookie), true)
    assert.equal((await call(env, '/api/order', { json: {}, cookie })).status, 409)
    env.VIP_EMAILS = 'other@b.co'
    assert.equal(await entitled(env, cookie), false)
  })

  it('不在名單、只有部分相符、沒設定，都不解鎖', async () => {
    const env = makeEnv({ VIP_EMAILS: 'xmom@example.com;mom@example.com.tw' })
    const cookie = await registerEmail(env, 'mom@example.com')
    assert.equal(await entitled(env, cookie), false)
    env.VIP_EMAILS = undefined
    assert.equal(await entitled(env, cookie), false)
  })
})
