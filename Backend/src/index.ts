import { connectDatabase } from './database'
import { createAuth } from './auth'
import { createApplication, transaction } from './application'
import { createEmailSender } from './email'
import { loadSettings } from './settings'
import { NotificationSpool } from './notification-spool'
import { processNotification } from './iap'

const settings = loadSettings()

/** Sends Brevo requests to BREVO_API_URL when set (local end-to-end runs). */
function brevoFetch(override: string | undefined): typeof fetch {
  if (!override) return fetch
  const target = new URL(override)
  return Object.assign(
    (input: RequestInfo | URL, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : input)
      if (url.origin !== 'https://api.brevo.com')
        throw new Error('Unexpected email provider request')
      url.protocol = target.protocol
      url.host = target.host
      return fetch(url, init)
    },
    { preconnect: fetch.preconnect }
  )
}
const { db, pool } = connectDatabase(settings.DATABASE_URL)
const spool = new NotificationSpool(settings.NOTIFICATION_SPOOL)
const sendEmail = createEmailSender(
  pool,
  {
    key: settings.BREVO_API_KEY,
    from: settings.AUTH_EMAIL_FROM,
    dailyLimit: settings.AUTH_EMAIL_DAILY_LIMIT,
    origin: new URL(settings.BETTER_AUTH_URL).origin
  },
  brevoFetch(settings.BREVO_API_URL)
)
const auth = createAuth(db, {
  baseURL: settings.BETTER_AUTH_URL,
  secret: settings.BETTER_AUTH_SECRET,
  powerSyncURL: settings.POWERSYNC_URL,
  google: {
    clientId: settings.GOOGLE_CLIENT_ID,
    clientSecret: settings.GOOGLE_CLIENT_SECRET
  },
  apple: {
    clientId: settings.APPLE_CLIENT_ID,
    clientSecret: settings.APPLE_CLIENT_SECRET,
    appBundleIdentifier: 'app.getmoss.moss'
  },
  sendEmail
})
const app = createApplication({
  auth,
  pool,
  origin: settings.BETTER_AUTH_URL,
  appleEnvironments: settings.APPLE_ENVIRONMENTS,
  spool,
  sendEmail
})
const server = Bun.serve({
  port: settings.PORT,
  hostname: '0.0.0.0',
  maxRequestBodySize: 1024 * 1024,
  idleTimeout: 60,
  fetch: app
})
let replaying = false
const timer = setInterval(async () => {
  if (replaying) return
  replaying = true
  try {
    await spool.replay((payload) =>
      transaction(pool, (c) =>
        processNotification(c, payload, settings.APPLE_ENVIRONMENTS)
      )
    )
  } catch {
    /* Retained bytes retry after recovery/identity import completes. */
  } finally {
    replaying = false
  }
}, 30_000)
process.on('SIGTERM', async () => {
  clearInterval(timer)
  await server.stop()
  await pool.end()
})
