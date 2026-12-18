// Fails a run whose Xcode result bundle is missing, failed, skipped tests,
// expected failures or retries, or ran fewer tests than the committed floor.
//
//   bun Scripts/e2e/verify-xcresult.ts --minimum <n> <path.xcresult>
//
// Kept identical in every app.
import { existsSync } from 'node:fs'
import { spawnSync } from 'node:child_process'

type Summary = {
  result?: string
  totalTestCount?: number
  passedTests?: number
  failedTests?: number
  skippedTests?: number
  expectedFailures?: number
}
type Node = {
  name?: string
  nodeType?: string
  result?: string
  children?: Node[]
}

function fail(message: string): never {
  console.error('verify-xcresult: ' + message)
  process.exit(1)
}

const args = process.argv.slice(2)
const flag = args.indexOf('--minimum')
const minimum = flag >= 0 ? Number(args[flag + 1]) : NaN
const bundle = args.filter((_, index) => index !== flag && index !== flag + 1)[0]
if (!Number.isInteger(minimum) || minimum < 1 || !bundle)
  fail('usage: bun Scripts/e2e/verify-xcresult.ts --minimum <n> <path.xcresult>')
if (!existsSync(bundle)) fail(`${bundle} does not exist; the test run produced no results`)

function xcresult(kind: 'summary' | 'tests'): unknown {
  const run = spawnSync(
    'xcrun',
    ['xcresulttool', 'get', 'test-results', kind, '--path', bundle, '--format', 'json'],
    { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }
  )
  if (run.status !== 0) fail(`xcresulttool ${kind} failed: ${run.stderr.trim()}`)
  return JSON.parse(run.stdout)
}

const summary = xcresult('summary') as Summary
const total = summary.totalTestCount ?? 0
const counts = {
  total,
  passed: summary.passedTests ?? 0,
  failed: summary.failedTests ?? 0,
  skipped: summary.skippedTests ?? 0,
  expectedFailures: summary.expectedFailures ?? 0
}

// A retried test appears as a test case with more than one repetition, or as
// a test case listed more than once.
const retried: string[] = []
const seen = new Map<string, number>()
function walk(node: Node, path: string[]) {
  const here = node.name ? [...path, node.name] : path
  if (node.nodeType === 'Test Case') {
    const key = here.join(' › ')
    seen.set(key, (seen.get(key) ?? 0) + 1)
    const repetitions = (node.children ?? []).filter(
      (child) => child.nodeType === 'Repetition'
    )
    if (repetitions.length > 1) retried.push(key)
  }
  for (const child of node.children ?? []) walk(child, here)
}
const tests = xcresult('tests') as { testNodes?: Node[] }
for (const node of tests.testNodes ?? []) walk(node, [])
for (const [key, count] of seen) if (count > 1) retried.push(key)

console.log(`verify-xcresult: ${bundle} ${JSON.stringify(counts)}`)
const problems: string[] = []
if (summary.result !== 'Passed') problems.push(`result is ${summary.result ?? 'missing'}`)
if (counts.failed) problems.push(`${counts.failed} failed`)
if (counts.skipped) problems.push(`${counts.skipped} skipped`)
if (counts.expectedFailures) problems.push(`${counts.expectedFailures} expected failures`)
if (retried.length) problems.push(`retried: ${[...new Set(retried)].join(', ')}`)
if (total < minimum) problems.push(`${total} tests ran, fewer than the minimum ${minimum}`)
if (problems.length) fail(problems.join('; '))
console.log(`verify-xcresult: ${total} tests passed (minimum ${minimum})`)
