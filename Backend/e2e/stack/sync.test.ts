// Journeys across the real API, PostgreSQL and PowerSync service, with
// PowerSync clients standing in for phones. Run with `bun run test:stack`.
import { afterAll, afterEach, beforeAll, expect, test } from 'bun:test'
import { mkdtemp, rm } from 'node:fs/promises'
import { join } from 'node:path'
import { tmpdir } from 'node:os'
import { startStack, type Account, type Stack } from '../stack'
import { api, appPermanentRejectionCodes, device, type Device } from './devices'

let stack: Stack
let directory: string
const devices: Device[] = []

beforeAll(async () => {
  stack = await startStack({
    sync: true,
    logDirectory: process.env.E2E_LOG_DIR ?? tmpdir()
  })
  directory = await mkdtemp(
    join(process.env.E2E_RUN_DIR ?? tmpdir(), 'devices-')
  )
}, 120_000)

// Each test's phones disconnect when it ends, so one test's connections never
// count against the next test's (the storage role has the same 32-connection
// limit as on Herman).
afterEach(async () => {
  for (const phone of devices.splice(0)) await phone.close().catch(() => {})
})

afterAll(async () => {
  for (const phone of devices) await phone.close().catch(() => {})
  await stack?.stop()
  if (directory) await rm(directory, { recursive: true, force: true })
})

function phone(account: Account, name: string) {
  const created = device(
    stack,
    account,
    directory,
    `${name}-${crypto.randomUUID()}`
  )
  devices.push(created)
  return created
}

const tripRow = (owner: Account, title: string) => ({
  id: crypto.randomUUID(),
  owner_id: owner.id,
  title,
  destination: 'Lisbon',
  starts_at: '2027-05-01T00:00:00Z',
  ends_at: '2027-05-04T00:00:00Z'
})

async function insertTrip(phoneDB: Device, trip: ReturnType<typeof tripRow>) {
  await phoneDB.db.execute(
    'insert into trips(id, owner_id, title, destination, starts_at, ends_at) values (?, ?, ?, ?, ?, ?)',
    [
      trip.id,
      trip.owner_id,
      trip.title,
      trip.destination,
      trip.starts_at,
      trip.ends_at
    ]
  )
}

const serverTrip = async (id: string) =>
  (await stack.admin.query('select * from trips where id = $1', [id])).rows[0]

test('a trip saved offline survives a restart, uploads and reaches a fresh device', async () => {
  const owner = await stack.createAccount()
  const name = `offline-${crypto.randomUUID()}`
  const trip = tripRow(owner, 'Offline trip')

  const first = device(stack, owner, directory, name)
  await insertTrip(first, trip)
  await first.close()
  expect(await serverTrip(trip.id)).toBeUndefined()

  // The same database file reopened, as after the app is relaunched.
  const relaunched = device(stack, owner, directory, name)
  devices.push(relaunched)
  expect((await relaunched.db.getCrudBatch())?.crud).toHaveLength(1)
  await relaunched.connect()
  await relaunched.drained()
  expect((await serverTrip(trip.id))?.title).toBe('Offline trip')

  const fresh = phone(owner, 'fresh')
  await fresh.connect()
  await fresh.waitFor<{ title: string }>(
    'select title from trips where id = ?',
    [trip.id],
    (rows) => rows[0]?.title === 'Offline trip'
  )
})

test('edits and deletions reach the owner’s other devices', async () => {
  const owner = await stack.createAccount()
  const trip = tripRow(owner, 'Before')
  const phoneA = phone(owner, 'a')
  const phoneB = phone(owner, 'b')
  await Promise.all([phoneA.connect(), phoneB.connect()])
  await insertTrip(phoneA, trip)
  await phoneB.waitFor(
    'select id from trips where id = ?',
    [trip.id],
    (rows) => rows.length === 1
  )

  await phoneA.db.execute('update trips set title = ? where id = ?', [
    'After',
    trip.id
  ])
  await phoneB.waitFor<{ title: string }>(
    'select title from trips where id = ?',
    [trip.id],
    (rows) => rows[0]?.title === 'After'
  )

  const deletedAt = new Date().toISOString()
  await phoneB.db.execute('update trips set deleted_at = ? where id = ?', [
    deletedAt,
    trip.id
  ])
  await phoneA.waitFor<{ deleted_at: string | null }>(
    'select deleted_at from trips where id = ?',
    [trip.id],
    (rows) => Boolean(rows[0]?.deleted_at)
  )
  expect((await serverTrip(trip.id))?.deleted_at).not.toBeNull()
})

test('another account never receives the owner’s trips and cannot change them', async () => {
  const owner = await stack.createAccount()
  const stranger = await stack.createAccount()
  const trip = tripRow(owner, 'Private trip')
  const ownerPhone = phone(owner, 'owner')
  await ownerPhone.connect()
  await insertTrip(ownerPhone, trip)
  await ownerPhone.drained()

  const strangerPhone = phone(stranger, 'stranger')
  await strangerPhone.connect()
  await strangerPhone.db.waitForFirstSync({
    signal: AbortSignal.timeout(20_000)
  })
  expect(
    await strangerPhone.db.getAll('select id from trips where owner_id = ?', [
      owner.id
    ])
  ).toHaveLength(0)

  for (const change of [
    { op: 'patch', data: { title: 'Stolen' } },
    { op: 'delete', data: {} },
    { op: 'put', data: { ...trip, owner_id: owner.id, title: 'Overwritten' } }
  ]) {
    const response = await api(stack, '/api/sync/upload', stranger.token, {
      table: 'trips',
      id: trip.id,
      ...change
    })
    expect(response.status).toBeGreaterThanOrEqual(400)
  }
  const row = await serverTrip(trip.id)
  expect(row.title).toBe('Private trip')
  expect(row.deleted_at).toBeNull()
})

test('a third free trip is refused permanently and deleting a trip never restores allowance', async () => {
  const owner = await stack.createAccount()
  const ownerPhone = phone(owner, 'quota')
  await ownerPhone.connect()
  const trips = [tripRow(owner, 'One'), tripRow(owner, 'Two')]
  for (const trip of trips) await insertTrip(ownerPhone, trip)
  await ownerPhone.drained()
  await ownerPhone.waitFor<{ lifetime_count: number }>(
    'select lifetime_count from trip_creation_quotas where id = ?',
    [owner.id],
    (rows) => Number(rows[0]?.lifetime_count) === 2
  )
  const status = await api(stack, '/api/trips/status', owner.token)
  expect(status.body).toMatchObject({ lifetime_count: 2, free_limit: 2 })

  await ownerPhone.db.execute('update trips set deleted_at = ? where id = ?', [
    new Date().toISOString(),
    trips[0]!.id
  ])
  const third = tripRow(owner, 'Three')
  await insertTrip(ownerPhone, third)
  await ownerPhone.drained()

  expect(ownerPhone.rejections).toContainEqual({ status: 422, code: 'MX001' })
  expect(appPermanentRejectionCodes.has('MX001')).toBe(true)
  expect(await serverTrip(third.id)).toBeUndefined()
  // The refused trip is removed again locally once PowerSync restores server state.
  await ownerPhone.waitFor(
    'select id from trips where id = ?',
    [third.id],
    (rows) => rows.length === 0
  )
  expect(
    (await api(stack, '/api/trips/status', owner.token)).body
  ).toMatchObject({
    lifetime_count: 2
  })
})

test('a refused change is acknowledged and the next queued change still uploads', async () => {
  const owner = await stack.createAccount()
  const ownerPhone = phone(owner, 'queue')
  // An itinerary item for a trip that does not exist is invalid (MX003), and
  // must not hold back the valid trip queued after it.
  const orphan = crypto.randomUUID()
  await ownerPhone.db.execute(
    'insert into itinerary_items(id, owner_id, trip_id, kind, title, starts_at, sort_order) values (?, ?, ?, ?, ?, ?, ?)',
    [
      orphan,
      owner.id,
      crypto.randomUUID(),
      'activity',
      'Orphan',
      '2027-05-01T10:00:00Z',
      0
    ]
  )
  const trip = tripRow(owner, 'After the refusal')
  await insertTrip(ownerPhone, trip)
  await ownerPhone.connect()
  await ownerPhone.drained()
  expect(ownerPhone.rejections).toHaveLength(1)
  expect(appPermanentRejectionCodes.has(ownerPhone.rejections[0]!.code)).toBe(
    true
  )
  expect((await serverTrip(trip.id))?.title).toBe('After the refusal')
  // The refused row is rolled back on the phone once PowerSync restores
  // server state, while the accepted trip stays.
  await ownerPhone.waitFor(
    'select id from itinerary_items where id = ?',
    [orphan],
    (rows) => rows.length === 0
  )
  await ownerPhone.waitFor(
    'select id from trips where id = ?',
    [trip.id],
    (rows) => rows.length === 1
  )
})

test('writes wait while the backup snapshot is stale and succeed once it is fresh', async () => {
  const owner = await stack.createAccount()
  const trip = tripRow(owner, 'Waits for the snapshot')
  await stack.setLease('stale')
  try {
    const refused = await fetch(stack.apiURL + '/api/sync/upload', {
      method: 'POST',
      headers: {
        authorization: 'Bearer ' + owner.token,
        'content-type': 'application/json'
      },
      body: JSON.stringify({
        table: 'trips',
        id: trip.id,
        op: 'put',
        data: trip
      })
    })
    expect(refused.status).toBe(503)
    expect(refused.headers.get('retry-after')).toBe('60')
    // A temporary refusal is not permanent, so the app keeps it queued.
    const code = String(((await refused.json()) as { code?: string }).code)
    expect(appPermanentRejectionCodes.has(code)).toBe(false)
    expect(await serverTrip(trip.id)).toBeUndefined()
  } finally {
    await stack.setLease('fresh')
  }
  const ownerPhone = phone(owner, 'lease')
  await insertTrip(ownerPhone, trip)
  await ownerPhone.connect()
  await ownerPhone.drained()
  expect((await serverTrip(trip.id))?.title).toBe('Waits for the snapshot')
})

test('a shared trip reaches an editor, whose plans belong to the owner, until they are removed', async () => {
  const owner = await stack.createAccount()
  const editor = await stack.createAccount()
  const viewer = await stack.createAccount()
  const trip = tripRow(owner, 'Shared trip')
  const ownerPhone = phone(owner, 'share-owner')
  await ownerPhone.connect()
  await insertTrip(ownerPhone, trip)
  await ownerPhone.drained()

  for (const [member, role] of [
    [editor, 'editor'],
    [viewer, 'viewer']
  ] as const) {
    const invite = await api(stack, '/api/sharing/trip/invite', owner.token, {
      space_id: trip.id,
      email: member.email,
      role
    })
    expect(invite.status).toBe(200)
    const incoming = await api(
      stack,
      '/api/sharing/trip/incoming',
      member.token,
      {}
    )
    const invites =
      (incoming.body as unknown as { invites?: { id: string }[] }).invites ??
      (incoming.body as unknown as { id: string }[])
    const accepted = await api(
      stack,
      '/api/sharing/trip/accept',
      member.token,
      {
        invite_id: invites[0]!.id
      }
    )
    expect(accepted.status).toBe(200)
  }

  const editorPhone = phone(editor, 'share-editor')
  await editorPhone.connect()
  await editorPhone.waitFor(
    'select id from trips where id = ?',
    [trip.id],
    (rows) => rows.length === 1
  )
  const plan = crypto.randomUUID()
  await editorPhone.db.execute(
    'insert into itinerary_items(id, owner_id, trip_id, kind, title, starts_at, sort_order) values (?, ?, ?, ?, ?, ?, ?)',
    [
      plan,
      owner.id,
      trip.id,
      'activity',
      'Editor plan',
      '2027-05-02T10:00:00Z',
      0
    ]
  )
  await editorPhone.drained()
  await ownerPhone.waitFor<{ owner_id: string }>(
    'select owner_id from itinerary_items where id = ?',
    [plan],
    (rows) => rows[0]?.owner_id === owner.id
  )

  const viewerChange = await api(stack, '/api/sync/upload', viewer.token, {
    table: 'trips',
    id: trip.id,
    op: 'patch',
    data: { title: 'Viewer edit' }
  })
  // Read-only refusals are 403 with MX003, which the app's queue acknowledges.
  expect(viewerChange.status).toBe(403)
  expect(viewerChange.body?.code).toBe('MX003')
  expect(appPermanentRejectionCodes.has('MX003')).toBe(true)
  expect((await serverTrip(trip.id)).title).toBe('Shared trip')

  const removed = await api(
    stack,
    '/api/sharing/trip/remove_member',
    owner.token,
    {
      space_id: trip.id,
      user_id: editor.id
    }
  )
  expect(removed.status).toBe(200)
  await editorPhone.waitFor(
    'select id from trips where id = ?',
    [trip.id],
    (rows) => rows.length === 0
  )
})

test('a change queued before its author lost access is refused permanently, not retried forever', async () => {
  const owner = await stack.createAccount()
  const editor = await stack.createAccount()
  const trip = tripRow(owner, 'Access ends')
  const ownerPhone = phone(owner, 'revoke-owner')
  await ownerPhone.connect()
  await insertTrip(ownerPhone, trip)
  await ownerPhone.drained()
  await api(stack, '/api/sharing/trip/invite', owner.token, {
    space_id: trip.id,
    email: editor.email,
    role: 'editor'
  })
  const incoming = await api(
    stack,
    '/api/sharing/trip/incoming',
    editor.token,
    {}
  )
  const invites =
    (incoming.body as unknown as { invites?: { id: string }[] }).invites ??
    (incoming.body as unknown as { id: string }[])
  await api(stack, '/api/sharing/trip/accept', editor.token, {
    invite_id: invites[0]!.id
  })
  await api(stack, '/api/sharing/trip/remove_member', owner.token, {
    space_id: trip.id,
    user_id: editor.id
  })

  // What the editor's phone sends when it reconnects with an edit made offline.
  const late = await api(stack, '/api/sync/upload', editor.token, {
    table: 'trips',
    id: trip.id,
    op: 'patch',
    data: { title: 'Edited offline' }
  })
  expect(late.status).toBeGreaterThanOrEqual(400)
  expect(appPermanentRejectionCodes.has(String(late.body?.code))).toBe(true)
  expect((await serverTrip(trip.id)).title).toBe('Access ends')
})
