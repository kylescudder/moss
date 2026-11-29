import type { PoolClient } from 'pg'
import { z } from 'zod'
import { validatePlanPhotos, validatePlanPhotoChange } from './plan-photos'

export class RequestError extends Error {
  constructor(
    public code: string,
    public status: number,
    message: string
  ) {
    super(message)
  }
}

const columns = {
  profiles: ['username', 'display_name', 'deleted_at'],
  trips: [
    'title',
    'destination',
    'starts_at',
    'ends_at',
    'notes',
    'deleted_at'
  ],
  plan_photos: ['item_id', 'trip_id', 'jpeg', 'favorite_slot', 'deleted_at'],
  itinerary_items: [
    'trip_id',
    'kind',
    'title',
    'location_name',
    'destination_name',
    'transport_mode',
    'starts_at',
    'ends_at',
    'notes',
    'photos_json',
    'visited_at',
    'sort_order',
    'deleted_at'
  ]
} as const

export const writableTable = z.enum([
  'profiles',
  'trips',
  'itinerary_items',
  'plan_photos'
])
const upload = z
  .object({
    table: writableTable,
    id: z.uuid(),
    op: z.enum(['put', 'patch', 'delete']),
    data: z
      .record(z.string(), z.union([z.string(), z.number(), z.null()]))
      .default({})
  })
  .strict()

// Every statement uses the restricted runtime role and transaction-local user ID.
// RLS protects reads and mutations even if a future query omits its owner filter.
export async function uploadChange(
  client: PoolClient,
  userID: string,
  input: unknown
) {
  const parsed = upload.safeParse(input)
  if (!parsed.success)
    throw new RequestError('invalid_request', 422, 'Invalid sync change.')
  const { table, id, op, data } = parsed.data
  if (table === 'plan_photos' && !validatePlanPhotoChange(data, op))
    throw new RequestError(
      'MX003',
      422,
      'Invalid photo. Choose a smaller JPEG and up to three favourites.'
    )
  if (table === 'itinerary_items' && data.photos_json !== undefined) {
    if (!validatePlanPhotos(data.photos_json))
      throw new RequestError(
        'MX003',
        422,
        'Invalid plan photos. Choose up to three smaller images.'
      )
  }
  if (table === 'itinerary_items' && data.visited_at !== undefined) {
    if (
      data.visited_at !== null &&
      !z.iso.datetime({ offset: true }).safeParse(data.visited_at).success
    )
      throw new RequestError('MX003', 422, 'Invalid visit date.')
  }
  if (table === 'trips' && op === 'put') {
    // Serialize the existence check with the transactional lifetime ledger.
    await client.query('select id from profiles where id = $1 for update', [
      userID
    ])
  }
  // Items belong to their trip's owner, whoever on the trip adds them, so a
  // shared trip's itinerary syncs to everyone it is shared with.
  let ownerID = userID
  if (
    (table === 'itinerary_items' || table === 'plan_photos') &&
    typeof data.trip_id === 'string'
  ) {
    const trip = await client.query(
      'select owner_id from trips where id = $1',
      [data.trip_id]
    )
    if (trip.rowCount === 1) ownerID = String(trip.rows[0].owner_id)
    if (table === 'plan_photos') {
      const access = await client.query(
        'select public.can_edit_trip($1) as allowed',
        [data.trip_id]
      )
      if (trip.rowCount !== 1 || !access.rows[0]?.allowed)
        throw new RequestError(
          'MX003',
          403,
          'This trip is read-only or unavailable.'
        )
    }
  }
  if (
    (data.owner_id !== undefined && data.owner_id !== ownerID) ||
    (table === 'profiles' && id !== userID)
  ) {
    throw new RequestError(
      'MX003',
      403,
      'Record owner does not match the signed-in account.'
    )
  }
  const allowed = new Set<string>(columns[table])
  const ignored = new Set(['id', 'owner_id', 'created_at', 'updated_at'])
  if (Object.keys(data).some((key) => !allowed.has(key) && !ignored.has(key))) {
    throw new RequestError('invalid_request', 422, 'Unexpected record field.')
  }
  const existing = await client.query(
    `select ${table === 'plan_photos' ? 'id, owner_id, trip_id, item_id' : 'id'} from ${table} where id = $1`,
    [id]
  )
  if (op !== 'put' && existing.rowCount !== 1)
    throw new RequestError('MX003', 403, 'Record is unavailable.')
  if (op === 'delete') {
    if (table === 'profiles')
      throw new RequestError(
        'MX003',
        403,
        'Use account deletion to remove a profile.'
      )
    const deleted = await client.query(
      `update ${table} set deleted_at = coalesce(deleted_at, statement_timestamp()) where id = $1`,
      [id]
    )
    // RLS hides the row from a viewer's update: refuse it rather than drop it.
    if (deleted.rowCount !== 1)
      throw new RequestError('MX003', 403, 'Record is read-only.')
    return
  }
  // An earlier batch may have inserted the trip before a later item failed.
  // A replay succeeds only for a currently existing row visible to this owner.
  if (table === 'trips' && op === 'put' && existing.rowCount === 1) return
  if (table === 'plan_photos' && op === 'put' && existing.rowCount === 1) {
    const photo = existing.rows[0]!
    if (
      photo.owner_id !== ownerID ||
      photo.trip_id !== data.trip_id ||
      photo.item_id !== data.item_id
    )
      throw new RequestError('MX003', 422, 'Photo identity cannot change.')
    // Photo inserts are immutable. A retry must not replay an old favourite
    // slot over later patches or resurrect a removed attachment.
    return
  }
  const keys = Object.keys(data).filter((key) => allowed.has(key))
  const values: unknown[] = keys.map((key) => data[key])
  if (existing.rowCount === 1) {
    if (!keys.length) return
    const updated = await client.query(
      `update ${table} set ${keys.map((key, i) => `"${key}" = $${i + 2}`).join(', ')} where id = $1`,
      [id, ...values]
    )
    if (updated.rowCount !== 1)
      throw new RequestError('MX003', 403, 'Record is read-only.')
  } else {
    const names = ['id', ...(table === 'profiles' ? [] : ['owner_id']), ...keys]
    const params = [id, ...(table === 'profiles' ? [] : [ownerID]), ...values]
    await client.query(
      `insert into ${table} (${names.map((n) => `"${n}"`).join(',')}) values (${params.map((_, i) => '$' + (i + 1)).join(',')})`,
      params
    )
  }
}
