// Runs the native UI tests (MossUITests) in a dedicated iOS simulator against
// the local stack:
//
//   bun e2e/ios.ts            MossE2E scheme: real API, PostgreSQL and PowerSync
//   bun e2e/ios.ts --only AuthFlowUITests/testSigningOutReturnsToSignInAndStaysSignedOut
//
// The app is a Debug build whose API_URL/POWERSYNC_URL point at the local
// stack (command-line build settings; Config/Secrets.xcconfig is untouched).
// A loopback fixture server lets tests create verified accounts through the
// real API, stop and start the API and read the database; it never signs the
// app in. Results land in build/e2e/<scheme>/<commit>/ and the run fails on
// any failed, skipped or retried test or a count below the committed minimum.
import { spawn, spawnSync } from 'node:child_process'
import { copyFile, mkdir, rm, writeFile } from 'node:fs/promises'
import { existsSync } from 'node:fs'
import { join } from 'node:path'
import { minimumTests } from './minimum-tests'
import { startStack, stopOnSignals, type Stack } from './stack'

const args = process.argv.slice(2)
const only = args.flatMap((arg, index) =>
  args[index - 1] === '--only' ? [arg] : []
)
// The app creates trips only once PowerSync has delivered the account's
// allowance row, so every journey runs with the PowerSync service (Docker).
const scheme = 'MossE2E'
const root = new URL('../..', import.meta.url).pathname
const git = (...command: string[]) =>
  spawnSync('git', command, { cwd: root, encoding: 'utf8' }).stdout.trim()
const sha = git('rev-parse', 'HEAD')
const dirty = git('status', '--porcelain') !== ''
const output = join(root, 'build', 'e2e', scheme, sha.slice(0, 12))
await rm(output, { recursive: true, force: true })
await mkdir(output, { recursive: true })

function run(command: string, commandArgs: string[], cwd = root) {
  const result = spawnSync(command, commandArgs, { cwd, encoding: 'utf8' })
  if (result.status !== 0)
    throw new Error(
      `${command} ${commandArgs.join(' ')} failed:\n${result.stderr || result.stdout}`
    )
  return result.stdout.trim()
}

/** The newest available iOS runtime and an iPhone it supports. */
function simulatorModel() {
  const list = JSON.parse(
    run('xcrun', ['simctl', 'list', '--json', 'runtimes', 'available'])
  ) as {
    runtimes: {
      identifier: string
      platform?: string
      version: string
      supportedDeviceTypes?: {
        identifier: string
        name: string
        productFamily?: string
      }[]
    }[]
  }
  const runtime = list.runtimes
    .filter((candidate) => candidate.platform === 'iOS')
    .sort((a, b) =>
      b.version.localeCompare(a.version, undefined, { numeric: true })
    )[0]
  const device = runtime?.supportedDeviceTypes?.find(
    (type) =>
      type.productFamily === 'iPhone' && !/mini|SE|Plus|Max/.test(type.name)
  )
  if (!runtime || !device)
    throw new Error('No iOS simulator runtime with an iPhone is installed')
  return {
    runtime: runtime.identifier,
    device: device.identifier,
    name: device.name
  }
}

let stack: Stack | undefined
let simulator: string | undefined
let fixture: ReturnType<typeof Bun.serve> | undefined
let exitCode = 1
const cleanUp = async () => {
  if (simulator) {
    // The app's own log (Log writes to OSLog), kept as evidence of what the
    // app saw, before the simulator and its logs are deleted.
    {
      const shown = spawnSync(
        'xcrun',
        [
          'simctl',
          'spawn',
          simulator,
          'log',
          'show',
          '--style',
          'compact',
          '--info',
          '--predicate',
          'subsystem == "app.getmoss.moss" OR (process == "Moss" AND messageType == error)'
        ],
        { encoding: 'utf8', maxBuffer: 256 * 1024 * 1024 }
      )
      await writeFile(
        join(output, 'app.log'),
        (shown.stdout ?? '') + (shown.stderr ?? '')
      )
    }
    spawnSync('xcrun', ['simctl', 'shutdown', simulator])
    spawnSync('xcrun', ['simctl', 'delete', simulator])
    simulator = undefined
  }
  await fixture?.stop(true)
  await stack?.stop()
}
stopOnSignals({ stop: cleanUp })

try {
  if (!existsSync(join(root, 'Config/Secrets.xcconfig')))
    await copyFile(
      join(root, 'Config/Secrets.xcconfig.example'),
      join(root, 'Config/Secrets.xcconfig')
    )
  run('xcodegen', ['generate', '--quiet'])

  stack = await startStack({ sync: true, logDirectory: output })
  const active = stack
  const token = crypto.randomUUID()
  const json = (body: unknown) => Response.json(body)
  fixture = Bun.serve({
    hostname: '127.0.0.1',
    port: 0,
    idleTimeout: 120,
    async fetch(request) {
      if (request.headers.get('authorization') !== `Bearer ${token}`)
        return new Response('Unauthorized', { status: 401 })
      const path = new URL(request.url).pathname
      const body =
        request.method === 'POST' &&
        request.headers.get('content-type')?.includes('json')
          ? ((await request.json()) as Record<string, unknown>)
          : {}
      try {
        if (path === '/accounts') {
          const account = await active.createAccount({
            verified: body.verified !== false
          })
          // Signing up and verifying can leave a session of the harness's
          // own. End it, so session counts below are the app's alone.
          await active.admin.query(
            'delete from auth_session where user_id = $1',
            [account.id]
          )
          return json({
            id: account.id,
            email: account.email,
            password: account.password
          })
        }
        if (path === '/api/stop') {
          await active.stopAPI()
          return json({ stopped: true })
        }
        if (path === '/api/start') {
          await active.startAPI()
          return json({ started: true })
        }
        // The simulator's requests carry no cf-connecting-ip, so every app
        // sign-in shares the loopback rate-limit bucket (5 a minute) that
        // phones behind Cloudflare each have to themselves. Tests clear it
        // before each launch; rate limiting itself stays on.
        if (path === '/rate-limits/reset') {
          const result = await active.admin.query(
            "delete from auth_rate_limit where key like '127.0.0.1|%'"
          )
          return json({ cleared: result.rowCount ?? 0 })
        }
        if (path === '/sessions/revoke') {
          const result = await active.admin.query(
            'delete from auth_session where user_id = (select id from auth_user where email = $1)',
            [String(body.email)]
          )
          return json({ revoked: result.rowCount ?? 0 })
        }
        if (path === '/sessions') {
          const result = await active.admin.query(
            'select count(*)::int as count from auth_session where user_id = (select id from auth_user where email = $1)',
            [String(body.email)]
          )
          return json({ count: result.rows[0]?.count ?? 0 })
        }
        if (path === '/trips') {
          const rows = await active.admin.query(
            'select t.id, t.title, t.deleted_at is not null as deleted from trips t join auth_user u on u.id = t.owner_id where u.email = $1 order by t.created_at',
            [String(body.email)]
          )
          return json(rows.rows)
        }
        return new Response('Not found', { status: 404 })
      } catch (error) {
        return new Response(String(error), { status: 500 })
      }
    }
  })

  const model = simulatorModel()
  simulator = run('xcrun', [
    'simctl',
    'create',
    `Moss E2E ${sha.slice(0, 7)}`,
    model.device,
    model.runtime
  ])
  run('xcrun', ['simctl', 'boot', simulator])
  run('xcrun', ['simctl', 'bootstatus', simulator, '-b'])

  const bundle = join(output, `${scheme}.xcresult`)
  const xcodebuild = spawn(
    'xcodebuild',
    [
      'test',
      '-project',
      'Moss.xcodeproj',
      '-scheme',
      scheme,
      '-destination',
      `id=${simulator}`,
      '-resultBundlePath',
      bundle,
      '-parallel-testing-enabled',
      'NO',
      ...only.map((test) => `-only-testing:MossUITests/${test}`),
      `API_URL=${stack.apiURL}`,
      `POWERSYNC_URL=${stack.syncURL}`,
      'POSTHOG_PROJECT_TOKEN=',
      'PUSH_GATEWAY_URL='
    ],
    {
      cwd: root,
      env: {
        ...process.env,
        TEST_RUNNER_MOSS_E2E_FIXTURE_URL: `http://127.0.0.1:${fixture.port}`,
        TEST_RUNNER_MOSS_E2E_FIXTURE_TOKEN: token
      },
      stdio: ['ignore', 'pipe', 'pipe']
    }
  )
  const log: Buffer[] = []
  for (const stream of [xcodebuild.stdout!, xcodebuild.stderr!])
    stream.on('data', (chunk: Buffer) => {
      log.push(chunk)
      const text = chunk.toString()
      for (const line of text.split('\n'))
        if (/Test Case .*(passed|failed|skipped)|error:|\*\* TEST/.test(line))
          console.log(line)
    })
  const testExit = await new Promise<number>((resolve) =>
    xcodebuild.on('close', (code) => resolve(code ?? 1))
  )
  await writeFile(join(output, 'xcodebuild.log'), Buffer.concat(log))

  const minimum = only.length ? 1 : minimumTests['ios-e2e']
  const verify = spawnSync(
    'bun',
    ['Scripts/e2e/verify-xcresult.ts', '--minimum', String(minimum), bundle],
    { cwd: root, encoding: 'utf8' }
  )
  process.stdout.write(verify.stdout)
  process.stderr.write(verify.stderr)
  if (existsSync(bundle))
    spawnSync('xcrun', [
      'xcresulttool',
      'export',
      'attachments',
      '--path',
      bundle,
      '--output-path',
      join(output, 'attachments')
    ])
  exitCode = testExit !== 0 ? testExit : (verify.status ?? 1)
  await writeFile(
    join(output, 'summary.json'),
    JSON.stringify(
      {
        scheme,
        partial: only.length ? only : undefined,
        commit: sha,
        dirty,
        simulator: model.name,
        xcodebuildExit: testExit,
        verifyExit: verify.status,
        result: verify.stdout.trim().split('\n'),
        artifacts: output
      },
      null,
      2
    ) + '\n'
  )
  console.log(
    `\n${scheme}: ${exitCode === 0 ? 'passed' : 'FAILED'} — artifacts in ${output}`
  )
} catch (error) {
  console.error(error)
  exitCode = 1
} finally {
  await cleanUp()
}
process.exit(exitCode)
