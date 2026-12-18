// The fewest tests each suite may report before its run fails. Raise a number
// when tests are added; lowering one needs a reason in the pull request. The
// backend floor is the one CI uses, from Scripts/ci/minimum-tests.
import { readFileSync } from 'node:fs'

const shared = readFileSync(
  new URL('../../Scripts/ci/minimum-tests', import.meta.url),
  'utf8'
)
const backend = Number(shared.match(/^BACKEND_TESTS=(\d+)$/m)?.[1])
if (!Number.isInteger(backend) || backend < 1)
  throw new Error('Scripts/ci/minimum-tests has no BACKEND_TESTS')

export const minimumTests = {
  backend,
  'backend-stack': 8,
  'ios-e2e': 15
} as const
