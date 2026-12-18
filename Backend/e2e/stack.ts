// A disposable local Moss backend for end-to-end tests: PostgreSQL provisioned
// and migrated exactly as on Herman (owner-role migrations, app roles, the
// powersync publication), the production API entry point (`bun dist/index.js`)
// and, when asked, the pinned PowerSync service container. Only Brevo is
// replaced, at its network boundary. Everything lives in a temporary folder and
// is removed by `stop()`, which the runners call on success, failure and signals.
import { spawn, spawnSync, type ChildProcess } from 'node:child_process'
import { createWriteStream, existsSync, type WriteStream } from 'node:fs'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { Pool } from 'pg'
import { deploymentConfig, identifier } from '../scripts/config'
import {
  provisionDatabases,
  provisionRoles,
  provisionSync
} from '../scripts/provision'
import { migrateDeployment } from '../scripts/infra-migrations'
import { migrateApplication } from '../db/application'
import { connectDatabase } from '../src/database'
import { startBrevoFixture, type BrevoFixture } from './brevo-fixture'

export type StackOptions = {
  /** Start the PowerSync service container too. Requires Docker. */
  sync: boolean
  /** Folder for logs; created by the caller. */
  logDirectory: string
}

export type Account = {
  id: string
  email: string
  password: string
  /** A bearer session token, present when the account is verified. */
  token: string
}

export type Stack = {
  apiURL: string
  /** The PowerSync origin the API signs tokens for (a placeholder without sync). */
  syncURL: string
  /** Superuser URL for assertions and fixture control. Never given to the API. */
  adminURL: string
  brevo: BrevoFixture
  admin: Pool
  createAccount(options?: {
    verified?: boolean
    name?: string
  }): Promise<Account>
  signIn(email: string, password: string): Promise<string>
  startAPI(): Promise<void>
  stopAPI(): Promise<void>
  setLease(state: 'fresh' | 'stale'): Promise<void>
  stop(): Promise<void>
}

const backend = new URL('..', import.meta.url).pathname
const powerSyncConfig = new URL('../deploy/powersync', import.meta.url).pathname
const postgresImage = 'postgres:18.6-alpine'

export async function freePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const server = createServer()
    server.unref()
    server.on('error', reject)
    server.listen(0, '127.0.0.1', () => {
      const address = server.address()
      server.close(() =>
        typeof address === 'object' && address
          ? resolve(address.port)
          : reject(new Error('No free port'))
      )
    })
  })
}

const secret = (bytes = 24) =>
  Buffer.from(crypto.getRandomValues(new Uint8Array(bytes))).toString('hex')

function run(command: string, args: string[], env?: Record<string, string>) {
  const result = spawnSync(command, args, {
    encoding: 'utf8',
    env: { ...process.env, ...env }
  })
  if (result.status !== 0)
    throw new Error(
      `${command} ${args.join(' ')} failed: ${result.stderr || result.stdout}`
    )
  return result.stdout.trim()
}

/** Homebrew's initdb/pg_ctl when installed, otherwise null (use Docker). */
function localPostgresBin(): string | null {
  if (process.env.E2E_POSTGRES === 'docker') return null
  for (const folder of [
    process.env.E2E_POSTGRES_BIN,
    '/opt/homebrew/opt/postgresql@18/bin',
    '/usr/local/opt/postgresql@18/bin'
  ])
    if (folder && existsSync(join(folder, 'initdb'))) return folder
  return null
}

async function waitFor(
  description: string,
  check: () => Promise<boolean>,
  timeoutMs: number,
  /** Returns why waiting is pointless (a process died), to fail at once. */
  stopped?: () => string | undefined
) {
  const deadline = Date.now() + timeoutMs
  while (Date.now() < deadline) {
    const reason = stopped?.()
    if (reason) throw new Error(`${description} stopped: ${reason}`)
    try {
      if (await check()) return
    } catch {
      /* not ready yet */
    }
    await Bun.sleep(250)
  }
  throw new Error(`${description} did not become ready in ${timeoutMs} ms`)
}

export type Postgres = {
  port: number
  /** Superuser connection URL for a database on this server. */
  url(database: string, user?: string, password?: string): string
  /** How a container started with `--add-host host.docker.internal:host-gateway` reaches it. */
  fromContainers: string
  /** The Docker network to join to reach it by name, when it runs in Docker. */
  dockerNetwork: string | null
}

/**
 * A disposable PostgreSQL 18 server with logical WAL: Homebrew's initdb/pg_ctl
 * when installed (LC_ALL=C, or Homebrew Postgres will not start), otherwise
 * the postgres image in Docker. Pushes its teardown onto `cleanups`.
 */
export async function startPostgres(options: {
  folder: string
  logDirectory: string
  runID: string
  label: string
  cleanups: (() => Promise<void> | void)[]
}): Promise<Postgres> {
  const { folder, runID, label, cleanups } = options
  // ---------------------------------------------------------------- Postgres
  const superPassword = secret()
  const postgresPort = await freePort()
  const bin = localPostgresBin()
  const dockerNetwork = `moss-e2e-${runID}`
  // How the PowerSync container reaches Postgres and the API.
  let postgresFromSync = ''
  const hostFromContainers = 'host.docker.internal'
  if (bin) {
    const data = join(folder, 'postgres')
    const passwordFile = join(folder, 'pwfile')
    await writeFile(passwordFile, superPassword, { mode: 0o600 })
    // Homebrew Postgres refuses to start without a locale in the environment.
    const env = { LC_ALL: 'C', LANG: 'C' }
    run(
      join(bin, 'initdb'),
      [
        '-D',
        data,
        '-U',
        'postgres',
        '--pwfile',
        passwordFile,
        '--auth-local=trust',
        '--auth-host=scram-sha-256',
        '-E',
        'UTF8',
        '--no-sync'
      ],
      env
    )
    run(
      join(bin, 'pg_ctl'),
      [
        '-D',
        data,
        '-l',
        join(options.logDirectory, 'postgres.log'),
        '-w',
        '-o',
        `-p ${postgresPort} -k ${folder} -c listen_addresses=127.0.0.1 -c wal_level=logical -c fsync=off -c max_connections=100`,
        'start'
      ],
      env
    )
    cleanups.push(() => {
      run(join(bin, 'pg_ctl'), ['-D', data, '-m', 'immediate', 'stop'], env)
    })
    postgresFromSync = `${hostFromContainers}:${postgresPort}`
  } else {
    run('docker', ['network', 'create', '--label', label, dockerNetwork])
    cleanups.push(() => {
      run('docker', ['network', 'rm', dockerNetwork])
    })
    const name = `moss-e2e-postgres-${runID}`
    run('docker', [
      'run',
      '-d',
      '--name',
      name,
      '--label',
      label,
      '--network',
      dockerNetwork,
      '--network-alias',
      'postgres',
      '-e',
      `POSTGRES_PASSWORD=${superPassword}`,
      '-p',
      `127.0.0.1:${postgresPort}:5432`,
      postgresImage,
      '-c',
      'wal_level=logical',
      '-c',
      'fsync=off'
    ])
    cleanups.push(() => {
      run('docker', ['rm', '-f', '-v', name])
    })
    postgresFromSync = 'postgres:5432'
  }
  const adminURL = `postgresql://postgres:${superPassword}@127.0.0.1:${postgresPort}/postgres`
  const databaseURL = (
    database: string,
    user = 'postgres',
    password = superPassword
  ) =>
    `postgresql://${user}:${encodeURIComponent(password)}@127.0.0.1:${postgresPort}/${database}`
  await waitFor(
    'PostgreSQL',
    async () => {
      const probe = new Pool({ connectionString: adminURL, max: 1 })
      try {
        await probe.query('select 1')
        return true
      } finally {
        await probe.end()
      }
    },
    30_000
  )
  return {
    port: postgresPort,
    url: databaseURL,
    fromContainers: postgresFromSync,
    dockerNetwork: bin ? null : dockerNetwork
  }
}

export async function startStack(options: StackOptions): Promise<Stack> {
  const config = await deploymentConfig()
  // Runners set E2E_RUN_DIR and E2E_RUN_ID so they can still clean up
  // (stop Postgres, remove labelled containers) if a test process is killed.
  const folder = await mkdtemp(
    join(process.env.E2E_RUN_DIR ?? tmpdir(), 'moss-e2e-')
  )
  const runID = `${process.env.E2E_RUN_ID ?? 'local'}-${secret(3)}`
  const label = `moss-e2e-run=${process.env.E2E_RUN_ID ?? 'local'}`
  const cleanups: (() => Promise<void> | void)[] = [
    () => rm(folder, { recursive: true, force: true })
  ]
  const logs: WriteStream[] = []
  const log = (name: string) => {
    const stream = createWriteStream(join(options.logDirectory, name), {
      flags: 'a'
    })
    logs.push(stream)
    return stream
  }
  let stopped = false
  const stop = async () => {
    if (stopped) return
    stopped = true
    for (const cleanup of cleanups.reverse()) {
      try {
        await cleanup()
      } catch (error) {
        console.error('e2e cleanup:', error)
      }
    }
    for (const stream of logs) stream.end()
  }

  try {
    // ---------------------------------------------------------------- Postgres
    const postgres = await startPostgres({
      folder,
      logDirectory: options.logDirectory,
      runID,
      label,
      cleanups
    })
    const databaseURL = postgres.url
    const adminURL = databaseURL('postgres')
    const postgresFromSync = postgres.fromContainers
    const hostFromContainers = 'host.docker.internal'

    // ------------------------------------------- provision as on Herman, then migrate
    const passwords = {
      runtime: secret(),
      sync: secret(),
      storage: secret()
    }
    const root = new Pool({ connectionString: adminURL, max: 1 })
    try {
      const client = await root.connect()
      try {
        await provisionDatabases(client, config)
      } finally {
        client.release()
      }
    } finally {
      await root.end()
    }
    const admin = new Pool({
      connectionString: databaseURL(config.database),
      max: 4
    })
    cleanups.push(() => admin.end())
    {
      const owner = identifier(config.ownerRole)
      const runtime = identifier(config.runtimeRole)
      // Herman's platform creates the runtime login and its schema defaults
      // before the app's own provisioning (mirrors scripts/ci-database.ts).
      if (
        !(
          await admin.query('select 1 from pg_roles where rolname=$1', [
            config.runtimeRole
          ])
        ).rowCount
      )
        await admin.query(
          `create role ${runtime} login nosuperuser nocreatedb nocreaterole noreplication nobypassrls noinherit connection limit 8`
        )
      for (const statement of [
        `grant connect on database ${identifier(config.database)} to ${owner}, ${runtime}`,
        'revoke all on schema public from public',
        `alter schema public owner to ${owner}`,
        `grant usage on schema public to ${runtime}`,
        `alter default privileges for role ${owner} in schema public grant select, insert, update, delete on tables to ${runtime}`,
        `alter default privileges for role ${owner} in schema public grant usage, select on sequences to ${runtime}`,
        `alter default privileges for role ${owner} revoke execute on functions from public`,
        `alter role ${runtime} password '${passwords.runtime}'`,
        `alter role ${identifier(config.syncStorageRole)} password '${passwords.storage}'`
      ])
        await admin.query(statement)
      const client = await admin.connect()
      try {
        await provisionRoles(client, config)
      } finally {
        client.release()
      }
    }
    {
      // Production migrations run with the owner credential, never as a superuser.
      const ownerURL = new URL(databaseURL(config.database))
      ownerURL.searchParams.set('options', `-c role=${config.ownerRole}`)
      const { db, pool } = connectDatabase(ownerURL.href)
      try {
        await migrateDeployment(db, pool, migrateApplication)
      } finally {
        await pool.end()
      }
    }
    if (options.sync) {
      const client = await admin.connect()
      try {
        await provisionSync(client, config)
      } finally {
        client.release()
      }
      await admin.query(
        `alter role ${identifier(config.syncRole)} password '${passwords.sync}'`
      )
    }

    // The recovery guard refuses writes once the verified snapshot is older
    // than 600 seconds; the harness plays the backup job and keeps it fresh.
    const setLease = async (state: 'fresh' | 'stale') => {
      const age = state === 'fresh' ? '0 seconds' : '2 hours'
      await admin.query(
        `insert into recovery_lease values (1, clock_timestamp() - interval '${age}', clock_timestamp() - interval '${age}', 'e2e-${state}') on conflict (id) do update set snapshot_started_at = excluded.snapshot_started_at, verified_at = excluded.verified_at, snapshot_id = excluded.snapshot_id`
      )
    }
    await setLease('fresh')
    let leaseState: 'fresh' | 'stale' = 'fresh'
    const leaseTimer = setInterval(() => {
      if (leaseState === 'fresh') void setLease('fresh').catch(() => {})
    }, 240_000)
    cleanups.push(() => clearInterval(leaseTimer))

    // --------------------------------------------------------------- Brevo
    const brevoKey = secret()
    const brevo = startBrevoFixture(brevoKey)
    cleanups.push(() => brevo.stop())

    // ----------------------------------------------------------------- API
    const apiPort = await freePort()
    const syncPort = await freePort()
    const apiURL = `http://127.0.0.1:${apiPort}`
    const syncURL = `http://127.0.0.1:${syncPort}`
    const spool = join(folder, 'notifications')
    run('mkdir', ['-p', spool])
    const build = spawnSync('bun', ['run', 'build'], {
      cwd: backend,
      encoding: 'utf8'
    })
    if (build.status !== 0) throw new Error('API build failed: ' + build.stderr)
    const apiEnv: Record<string, string> = {
      PATH: process.env.PATH ?? '',
      HOME: folder,
      NODE_ENV: 'development',
      DATABASE_URL:
        databaseURL(config.database, config.runtimeRole, passwords.runtime) +
        `?options=${encodeURIComponent(`-c role=${config.runtimeDefaultRole}`)}`,
      BETTER_AUTH_URL: apiURL,
      BETTER_AUTH_SECRET: secret(32),
      POWERSYNC_URL: syncURL,
      BREVO_API_KEY: brevoKey,
      BREVO_API_URL: brevo.url,
      AUTH_EMAIL_FROM: 'hello@example.test',
      AUTH_EMAIL_DAILY_LIMIT: '300',
      // Apple and Google are never contacted in these runs.
      APPLE_APP_ID: '1',
      APPLE_ENVIRONMENTS: 'Sandbox',
      APPLE_CLIENT_ID: 'e2e.invalid',
      APPLE_CLIENT_SECRET: 'e2e-unused',
      GOOGLE_CLIENT_ID: 'e2e.invalid',
      GOOGLE_CLIENT_SECRET: 'e2e-unused',
      NOTIFICATION_SPOOL: spool,
      PORT: String(apiPort)
    }
    let api: ChildProcess | null = null
    const apiLog = log('api.log')
    const startAPI = async () => {
      if (api) return
      const child = spawn('bun', ['dist/index.js'], {
        cwd: backend,
        env: apiEnv,
        stdio: ['ignore', 'pipe', 'pipe']
      })
      child.stdout!.pipe(apiLog, { end: false })
      child.stderr!.pipe(apiLog, { end: false })
      api = child
      await waitFor(
        'API',
        async () => {
          if (child.exitCode !== null)
            throw new Error(`API exited with ${child.exitCode}; see api.log`)
          return (await fetch(apiURL + '/health/live')).ok
        },
        30_000
      )
    }
    const stopAPI = async () => {
      const child = api
      if (!child) return
      api = null
      const exited = new Promise((resolve) => child.once('exit', resolve))
      child.kill('SIGTERM')
      await Promise.race([exited, Bun.sleep(5000)])
      if (child.exitCode === null) child.kill('SIGKILL')
    }
    cleanups.push(stopAPI)
    await startAPI()

    // ----------------------------------------------------------- PowerSync
    if (options.sync) {
      const name = `moss-e2e-sync-${runID}`
      const adminToken = secret()
      const image = (
        await readFile(
          new URL('../deploy/compose.shared.yaml', import.meta.url),
          'utf8'
        )
      ).match(
        /image:\s*(journeyapps\/powersync-service@sha256:[0-9a-f]{64})/
      )?.[1]
      if (!image) throw new Error('PowerSync image digest not found')
      const sync = (user: string, password: string, database: string) =>
        `postgresql://${user}:${password}@${postgresFromSync}/${database}`
      run('docker', [
        'run',
        '-d',
        '--name',
        name,
        '--label',
        label,
        ...(postgres.dockerNetwork
          ? ['--network', postgres.dockerNetwork]
          : []),
        '--add-host',
        `${hostFromContainers}:host-gateway`,
        '-p',
        `127.0.0.1:${syncPort}:8080`,
        '-v',
        `${powerSyncConfig}:/config:ro`,
        '-e',
        'POWERSYNC_CONFIG_PATH=/config/service.yaml',
        '-e',
        `PS_DATA_SOURCE_URI=${sync(config.syncRole, passwords.sync, config.database)}`,
        '-e',
        `PS_STORAGE_SOURCE_URI=${sync(config.syncStorageRole, passwords.storage, config.syncStorageDatabase)}`,
        '-e',
        `PS_JWKS_URL=http://${hostFromContainers}:${apiPort}/api/auth/jwks`,
        '-e',
        `PS_JWT_AUDIENCE=${syncURL}`,
        '-e',
        `PS_ADMIN_TOKEN=${adminToken}`,
        image,
        'start',
        '-r',
        'unified'
      ])
      cleanups.push(() => {
        const logsOut = spawnSync('docker', ['logs', name], {
          encoding: 'utf8'
        })
        log('powersync.log').write(
          (logsOut.stdout ?? '') + (logsOut.stderr ?? '')
        )
        run('docker', ['rm', '-f', '-v', name])
      })
      // A container that exits (for example because Docker's VM cannot see
      // the config folder: Colima shares only the home folder) fails at once
      // with its log instead of timing out.
      const syncStopped = () => {
        const state = spawnSync(
          'docker',
          ['inspect', '-f', '{{.State.Running}}', name],
          { encoding: 'utf8' }
        ).stdout.trim()
        if (state === 'true') return undefined
        const tail = spawnSync('docker', ['logs', '--tail', '20', name], {
          encoding: 'utf8'
        })
        const output = tail.stdout + tail.stderr
        // The pin is Herman's linux/arm64 image, which an x86_64 host
        // cannot start.
        const cause = output.includes('exec format error')
          ? `the container exited: ${image} is built for another CPU (run on an arm64 host)`
          : `the container exited. Is ${powerSyncConfig} visible to Docker?`
        return `${cause}\n${output}`
      }
      await waitFor(
        'PowerSync',
        async () => (await fetch(syncURL + '/probes/liveness')).ok,
        90_000,
        syncStopped
      )
      // Liveness comes before the sync rules finish their initial snapshot;
      // until then new rows are not streamed to clients.
      await waitFor(
        'PowerSync initial replication',
        async () => {
          const response = await fetch(syncURL + '/api/admin/v1/diagnostics', {
            method: 'POST',
            headers: {
              authorization: 'Bearer ' + adminToken,
              'content-type': 'application/json'
            },
            body: '{}'
          })
          const body = (await response.json()) as {
            data?: {
              active_sync_rules?: {
                errors?: unknown[]
                connections?: {
                  initial_replication_done?: boolean
                  tables?: { errors?: unknown[] }[]
                }[]
              }
            }
          }
          const rules = body.data?.active_sync_rules
          const connections = rules?.connections ?? []
          return (
            connections.length > 0 &&
            !rules?.errors?.length &&
            connections.every(
              (connection) =>
                connection.initial_replication_done &&
                (connection.tables ?? []).every(
                  (table) => !table.errors?.length
                )
            )
          )
        },
        90_000,
        syncStopped
      )
    }

    // --------------------------------------------------------- accounts
    let requestNumber = 0
    const authRequest = (path: string, body: unknown) =>
      fetch(`${apiURL}/api/auth/${path}`, {
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          origin: apiURL,
          // Each fixture request looks like a different client, so the real
          // per-address rate limits never throttle test setup.
          'cf-connecting-ip': `198.51.100.${(++requestNumber % 250) + 1}`
        },
        body: JSON.stringify(body)
      })
    const signIn = async (email: string, password: string) => {
      const response = await authRequest('sign-in/email', { email, password })
      const token = response.headers.get('set-auth-token')
      if (!response.ok || !token)
        throw new Error(`Fixture sign-in failed with ${response.status}`)
      return token
    }
    const createAccount = async (
      account: { verified?: boolean; name?: string } = {}
    ): Promise<Account> => {
      const email = `e2e-${crypto.randomUUID()}@example.test`
      const password = secret(12)
      const signup = await authRequest('sign-up/email', {
        email,
        password,
        name: account.name ?? 'E2E Traveller',
        callbackURL: 'moss://auth-callback'
      })
      if (!signup.ok)
        throw new Error(`Fixture sign-up failed with ${signup.status}`)
      const id = (
        await admin.query('select id from auth_user where email = $1', [email])
      ).rows[0]?.id as string
      if (account.verified === false) return { id, email, password, token: '' }
      const link = await brevo.waitForLink(email, /\/api\/auth\/verify-email/)
      const verify = await fetch(link, { redirect: 'manual' })
      if (verify.status >= 400)
        throw new Error(`Verification link failed with ${verify.status}`)
      return { id, email, password, token: await signIn(email, password) }
    }

    return {
      apiURL,
      syncURL,
      adminURL: databaseURL(config.database),
      brevo,
      admin,
      createAccount,
      signIn,
      startAPI,
      stopAPI,
      async setLease(state) {
        leaseState = state
        await setLease(state)
      },
      stop
    }
  } catch (error) {
    await stop()
    throw error
  }
}

/** Stops the stack when the process is interrupted. */
export function stopOnSignals(stack: { stop(): Promise<void> }) {
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP'] as const)
    process.once(signal, () => {
      void stack.stop().finally(() => process.exit(130))
    })
}
