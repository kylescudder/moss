import { afterAll, beforeAll, beforeEach, expect, test } from 'bun:test'
import { migrate } from 'drizzle-orm/node-postgres/migrator'
import { connectDatabase } from '../src/database'
import { createAuth } from '../src/auth'
import { createApplication } from '../src/application'

const url = process.env.TEST_DATABASE_URL
if (!url)
  throw new Error(
    'TEST_DATABASE_URL must point to a disposable PostgreSQL database'
  )
const { db, pool } = connectDatabase(url)
const origin = 'http://localhost:3148'
const sent: { email: string; url: string }[] = []
const auth = createAuth(db, {
  baseURL: origin,
  secret: 'moss-protected-routes-test-secret-123456789',
  powerSyncURL: 'http://localhost:8080',
  sendEmail: async (email: string, _kind: string, link: string) => {
    sent.push({ email, url: link })
  }
})
const app = createApplication({ auth, pool })

beforeAll(async () => {
  await migrate(db, { migrationsFolder: './drizzle' })
})
// Files share this database: other files leave the recovery lease stale and
// JWKS keys encrypted with their own secret. Clear the keys on the way out
// too, or the next file cannot decrypt the key this file's secret made.
beforeEach(async () => {
  await pool.query('truncate auth_jwks')
  await pool.query(
    "insert into recovery_lease values (1, clock_timestamp(), clock_timestamp(), 'routes-test') on conflict (id) do update set snapshot_started_at = excluded.snapshot_started_at, verified_at = excluded.verified_at"
  )
})
afterAll(async () => {
  await pool.query('truncate auth_jwks')
  await pool.end()
})

let requestNumber = 0
function authRequest(path: string, body: unknown) {
  return auth.handler(
    new Request(`${origin}/api/auth/${path}`, {
      method: 'POST',
      headers: {
        'cf-connecting-ip': '203.0.113.' + ((++requestNumber % 250) + 1),
        'content-type': 'application/json',
        origin
      },
      body: JSON.stringify(body)
    })
  )
}

async function signUp(verified: boolean) {
  const email = `routes-${crypto.randomUUID()}@example.test`
  const password = 'routes-password-123'
  const signup = await authRequest('sign-up/email', {
    email,
    password,
    name: 'Routes',
    callbackURL: 'moss://auth-callback'
  })
  expect(signup.status).toBe(200)
  if (verified)
    await auth.handler(
      new Request(sent.findLast((m) => m.email === email)!.url)
    )
  return { email, password }
}

// Every route that reads or changes account data, with a body it would accept.
const protectedRoutes: [string, string, unknown?][] = [
  ['GET', '/api/me'],
  ['DELETE', '/api/account'],
  ['POST', '/api/profile/name', { name: 'Someone' }],
  ['GET', '/api/trips/status'],
  [
    'POST',
    '/api/sync/upload',
    { table: 'trips', id: crypto.randomUUID(), op: 'put', data: { title: 'x' } }
  ],
  ['POST', '/api/iap/transactions', { signedTransactionInfo: 'x' }],
  ['POST', '/api/devices', { token: 'ab'.repeat(32), environment: 'sandbox' }],
  ['DELETE', '/api/devices', { token: 'ab'.repeat(32) }],
  ['GET', `/api/data/trips/${crypto.randomUUID()}`],
  ['POST', '/api/sharing/trip/incoming', {}],
  ['POST', '/api/sharing/library/incoming', {}],
  [
    'POST',
    '/api/sharing/trip/invite',
    { space_id: crypto.randomUUID(), email: 'x@example.test', role: 'viewer' }
  ]
]

function call(method: string, path: string, body: unknown, token?: string) {
  return app(
    new Request(origin + path, {
      method,
      headers: {
        'content-type': 'application/json',
        ...(token ? { authorization: 'Bearer ' + token } : {})
      },
      ...(body === undefined ? {} : { body: JSON.stringify(body) })
    })
  )
}

test('every account route refuses requests without a valid session', async () => {
  for (const [method, path, body] of protectedRoutes)
    for (const token of [undefined, 'not-a-session-token']) {
      const response = await call(method, path, body, token)
      expect({ method, path, token, status: response.status }).toEqual({
        method,
        path,
        token,
        status: 401
      })
      expect((await response.json()).code).toBe('MX002')
    }
})

test('a sync token is issued only to a signed-in account', async () => {
  for (const token of [undefined, 'not-a-session-token']) {
    const response = await call('GET', '/api/auth/token', undefined, token)
    expect(response.status).toBe(401)
  }
})

test('auth endpoints outside the approved list are not served', async () => {
  for (const path of [
    'list-sessions',
    'revoke-sessions',
    'update-user',
    'delete-user',
    'admin/list-users',
    'sign-in/anonymous'
  ]) {
    const response = await call('POST', '/api/auth/' + path, {})
    expect({ path, status: response.status }).toEqual({ path, status: 404 })
  }
})

test('an unverified account cannot sign in or reach account routes', async () => {
  const { email, password } = await signUp(false)
  const signin = await authRequest('sign-in/email', { email, password })
  expect(signin.status).toBe(403)
  expect(signin.headers.get('set-auth-token')).toBeNull()
})

test('wrong passwords are refused without a session', async () => {
  const { email } = await signUp(true)
  const signin = await authRequest('sign-in/email', {
    email,
    password: 'not-the-password'
  })
  expect(signin.status).toBe(401)
  expect(signin.headers.get('set-auth-token')).toBeNull()
})

test('a signed-out session no longer opens account routes', async () => {
  const { email, password } = await signUp(true)
  const signin = await authRequest('sign-in/email', { email, password })
  const token = signin.headers.get('set-auth-token')!
  expect((await call('GET', '/api/me', undefined, token)).status).toBe(200)
  const signout = await auth.handler(
    new Request(`${origin}/api/auth/sign-out`, {
      method: 'POST',
      headers: {
        authorization: 'Bearer ' + token,
        'content-type': 'application/json',
        origin
      },
      body: '{}'
    })
  )
  expect(signout.status).toBe(200)
  const after = await call('GET', '/api/me', undefined, token)
  expect(after.status).toBe(401)
  expect((await after.json()).code).toBe('MX002')
})
