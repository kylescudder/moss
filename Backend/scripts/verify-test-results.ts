// Fails a Bun test run whose JUnit report is missing, has failed, errored or
// skipped tests, or ran fewer tests than the committed floor.
//
//   bun test --reporter=junit --reporter-outfile=<junit.xml>
//   bun scripts/verify-test-results.ts --minimum <n> <junit.xml>
//
// Kept identical in every app.
import { existsSync, readFileSync } from 'node:fs'

function fail(message: string): never {
  console.error('verify-test-results: ' + message)
  process.exit(1)
}

const args = process.argv.slice(2)
const flag = args.indexOf('--minimum')
const minimum = flag >= 0 ? Number(args[flag + 1]) : NaN
const report = args.filter(
  (_, index) => index !== flag && index !== flag + 1
)[0]
if (!Number.isInteger(minimum) || minimum < 1 || !report)
  fail('usage: bun scripts/verify-test-results.ts --minimum <n> <junit.xml>')
if (!existsSync(report))
  fail(`${report} does not exist; the test run produced no report`)

const xml = readFileSync(report, 'utf8')
const cases = [
  ...xml.matchAll(/<testcase\b[^>]*?(\/>|>([\s\S]*?)<\/testcase>)/g)
]
const name = (tag: string) => /\bname="([^"]*)"/.exec(tag)?.[1] ?? '(unnamed)'
const failed = cases.filter((match) =>
  /<(failure|error)\b/.test(match[2] ?? '')
)
const skipped = cases.filter((match) => /<skipped\b/.test(match[2] ?? ''))
const seen = new Map<string, number>()
for (const match of cases) {
  const key =
    (/\bclassname="([^"]*)"/.exec(match[0])?.[1] ?? '') + ' › ' + name(match[0])
  seen.set(key, (seen.get(key) ?? 0) + 1)
}
const repeated = [...seen].filter(([, count]) => count > 1).map(([key]) => key)

const counts = {
  total: cases.length,
  failed: failed.length,
  skipped: skipped.length
}
console.log(`verify-test-results: ${report} ${JSON.stringify(counts)}`)
const problems: string[] = []
if (counts.failed)
  problems.push(`failed: ${failed.map((m) => name(m[0])).join(', ')}`)
if (counts.skipped)
  problems.push(`skipped: ${skipped.map((m) => name(m[0])).join(', ')}`)
if (repeated.length) problems.push(`ran more than once: ${repeated.join(', ')}`)
if (counts.total < minimum)
  problems.push(`${counts.total} tests ran, fewer than the minimum ${minimum}`)
if (problems.length) fail(problems.join('; '))
console.log(
  `verify-test-results: ${counts.total} tests passed (minimum ${minimum})`
)
