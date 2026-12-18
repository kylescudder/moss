// Runs a backend suite against disposable services and checks its results:
//
//   bun e2e/run.ts backend   existing integration tests (test/), CI-provisioned database
//   bun e2e/run.ts stack     API + PostgreSQL + PowerSync journeys (e2e/stack/)
//
// Works from a clean checkout: Homebrew PostgreSQL 18 or Docker for the
// database, and Docker for PowerSync. Reports, logs and a summary land in
// Backend/artifacts/<suite>/<commit>/. Everything started here is stopped and
// removed afterwards, including after a failure or Ctrl-C.
import { spawn, spawnSync } from 'node:child_process'
import { existsSync, readdirSync } from 'node:fs'
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { minimumTests } from './minimum-tests'
import { startPostgres } from './stack'

const [suite, ...only] = process.argv.slice(2)
if (suite !== 'backend' && suite !== 'stack') {
  console.error('usage: bun e2e/run.ts <backend|stack> [test files…]')
  process.exit(2)
}
const backend = new URL('..', import.meta.url).pathname
const git = (...args: string[]) =>
  spawnSync('git', args, { cwd: backend, encoding: 'utf8' }).stdout.trim()
const sha = git('rev-parse', 'HEAD')
const dirty = git('status', '--porcelain') !== ''
const output = join(backend, 'artifacts', suite, sha.slice(0, 12))
await rm(output, { recursive: true, force: true })
await mkdir(output, { recursive: true })
const runID = crypto.randomUUID().slice(0, 8)
const runDirectory = await mkdtemp(join(tmpdir(), 'moss-run-'))
const cleanups: (() => Promise<void> | void)[] = []

async function cleanUp() {
  for (const cleanup of cleanups.splice(0).reverse()) {
    try {
      await cleanup()
    } catch (error) {
      console.error('cleanup:', error)
    }
  }
  // Anything a killed test process left behind: labelled containers and
  // networks, and Postgres servers under this run's folder.
  const label = `label=moss-e2e-run=${runID}`
  const containers = spawnSync('docker', ['ps', '-aq', '--filter', label], {
    encoding: 'utf8'
  }).stdout?.trim()
  if (containers)
    spawnSync('docker', ['rm', '-f', '-v', ...containers.split('\n')])
  const networks = spawnSync(
    'docker',
    ['network', 'ls', '-q', '--filter', label],
    {
      encoding: 'utf8'
    }
  ).stdout?.trim()
  if (networks) spawnSync('docker', ['network', 'rm', ...networks.split('\n')])
  if (existsSync(runDirectory))
    for (const entry of readdirSync(runDirectory)) {
      const data = join(runDirectory, entry, 'postgres')
      if (existsSync(join(data, 'postmaster.pid')))
        spawnSync('pg_ctl', ['-D', data, '-m', 'immediate', 'stop'], {
          env: { ...process.env, LC_ALL: 'C' }
        })
    }
  await rm(runDirectory, { recursive: true, force: true })
}
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP'] as const)
  process.once(signal, () => {
    void cleanUp().finally(() => process.exit(130))
  })

function runLogged(
  command: string,
  args: string[],
  env: Record<string, string>
) {
  return new Promise<number>((resolve) => {
    const child = spawn(command, args, {
      cwd: backend,
      env: { ...process.env, ...env },
      stdio: ['ignore', 'pipe', 'pipe']
    })
    const chunks: Buffer[] = []
    for (const stream of [child.stdout!, child.stderr!])
      stream.on('data', (chunk: Buffer) => {
        chunks.push(chunk)
        process.stdout.write(chunk)
      })
    child.on('close', async (code) => {
      await writeFile(join(output, 'run.log'), Buffer.concat(chunks))
      resolve(code ?? 1)
    })
  })
}

let exitCode = 1
try {
  const env: Record<string, string> = {
    E2E_RUN_ID: runID,
    E2E_RUN_DIR: runDirectory,
    E2E_LOG_DIR: output,
    HUSKY: '0'
  }
  if (
    process.platform === 'darwin' &&
    !process.env.POWERSYNC_SQLITE_LIBRARY &&
    existsSync('/opt/homebrew/opt/sqlite/lib/libsqlite3.dylib')
  )
    env.POWERSYNC_SQLITE_LIBRARY =
      '/opt/homebrew/opt/sqlite/lib/libsqlite3.dylib'

  const junit = join(output, 'junit.xml')
  let tests: string[]
  if (suite === 'backend') {
    if (!process.env.TEST_DATABASE_URL) {
      // Provision exactly as CI does: scripts/ci-database.ts against a
      // disposable server, which writes the test database URLs to GITHUB_ENV.
      const folder = await mkdtemp(join(runDirectory, 'moss-e2e-'))
      const postgres = await startPostgres({
        folder,
        logDirectory: output,
        runID,
        label: `moss-e2e-run=${runID}`,
        cleanups
      })
      const envFile = join(runDirectory, 'github-env')
      await writeFile(envFile, '')
      const provision = spawnSync('bun', ['scripts/ci-database.ts'], {
        cwd: backend,
        encoding: 'utf8',
        env: {
          ...process.env,
          DATABASE_URL: postgres.url('postgres'),
          GITHUB_ENV: envFile
        }
      })
      if (provision.status !== 0)
        throw new Error('Database provisioning failed: ' + provision.stderr)
      for (const line of (await readFile(envFile, 'utf8')).split('\n')) {
        const [key, ...value] = line.split('=')
        if (key) env[key] = value.join('=')
      }
    }
    tests = ['test']
  } else tests = ['./e2e/stack']
  // A partial run (named files) still fails on failures and skips, but is not
  // held to the full suite's minimum.
  if (only.length) tests = only

  const testExit = await runLogged(
    'bun',
    [
      'test',
      ...tests,
      '--timeout',
      '90000',
      '--reporter=junit',
      `--reporter-outfile=${junit}`
    ],
    env
  )
  const verify = spawnSync(
    'bun',
    [
      '../Scripts/e2e/verify-test-results.ts',
      '--minimum',
      only.length
        ? '1'
        : String(
            minimumTests[suite === 'backend' ? 'backend' : 'backend-stack']
          ),
      junit
    ],
    { cwd: backend, encoding: 'utf8' }
  )
  process.stdout.write(verify.stdout)
  process.stderr.write(verify.stderr)
  exitCode = testExit !== 0 ? testExit : (verify.status ?? 1)
  await writeFile(
    join(output, 'summary.json'),
    JSON.stringify(
      {
        suite,
        partial: only.length ? only : undefined,
        commit: sha,
        dirty,
        testExit,
        verifyExit: verify.status,
        result: verify.stdout.trim().split('\n'),
        artifacts: output
      },
      null,
      2
    ) + '\n'
  )
  console.log(
    `\n${suite}: ${exitCode === 0 ? 'passed' : 'FAILED'} — artifacts in ${output}`
  )
} catch (error) {
  console.error(error)
  exitCode = 1
} finally {
  await cleanUp()
}
process.exit(exitCode)
