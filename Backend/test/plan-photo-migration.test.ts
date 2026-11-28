import { expect, test } from 'bun:test'
import { cp, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { Pool } from 'pg'
import { z } from 'zod'
import { migrate } from 'drizzle-orm/node-postgres/migrator'
import { connectDatabase } from '../src/database'
import { deploymentConfig, identifier } from '../scripts/config'

const testURL = process.env.TEST_DATABASE_URL
if (!testURL)
  throw new Error(
    'TEST_DATABASE_URL must point to a disposable PostgreSQL database'
  )

async function migrationsBefore(idx: number) {
  const folder = await mkdtemp(join(tmpdir(), 'moss-migrations-'))
  await cp('./drizzle', folder, { recursive: true })
  const journalFile = join(folder, 'meta/_journal.json')
  const journal = JSON.parse(await readFile(journalFile, 'utf8'))
  journal.entries = journal.entries.filter(
    (entry: { idx: number }) => entry.idx < idx
  )
  await writeFile(journalFile, JSON.stringify(journal))
  return folder
}

// Herman runs migrations as the owner role, while the DBA owns the publication.
test('owner-role migrations succeed beside a DBA-owned powersync publication', async () => {
  const config = await deploymentConfig()
  const owner = identifier(config.ownerRole)
  const admin = new Pool({ connectionString: testURL })
  const name = 'photo_publication_' + crypto.randomUUID().replaceAll('-', '')
  const folder = await migrationsBefore(10)
  await admin.query(`create database "${name}" owner ${owner}`)
  const fixtureURL = new URL(testURL!)
  fixtureURL.pathname = '/' + name
  const platform = new Pool({ connectionString: fixtureURL.href, max: 1 })
  const ownerURL = new URL(fixtureURL.href)
  ownerURL.searchParams.set('options', `-c role=${config.ownerRole}`)
  const { db, pool } = connectDatabase(ownerURL.href)
  try {
    await platform.query(`alter schema public owner to ${owner}`)
    await migrate(db, { migrationsFolder: folder })
    await platform.query('create publication powersync for table public.trips')
    await migrate(db, { migrationsFolder: './drizzle' })
    expect(
      (await pool.query("select to_regclass('public.plan_photos') as name"))
        .rows[0].name
    ).toBe('plan_photos')
    // provision-postgres.ts sync adds plan_photos from app.json syncTables.
    expect(config.syncTables).toContain('plan_photos')
    expect(
      (
        await platform.query(
          "select tablename from pg_publication_tables where pubname = 'powersync'"
        )
      ).rows.map((row) => row.tablename)
    ).toEqual(['trips'])
    // PlanPhotoTests.testLegacyPhotoIDsMatchMigration expects the same ID.
    expect(
      (
        await pool.query(
          "select public.legacy_plan_photo_id('3f2504e0-4f89-41d3-9a0c-0305e82c3301', '9b2c7f1e-5d3a-4c6b-8e1f-2a4d6c8e0b13')::text as id"
        )
      ).rows[0].id
    ).toBe('16e965fa-af05-4bc3-adac-83282dae160c')
  } finally {
    await pool.end()
    await platform.end()
    await admin.query(`drop database "${name}" with (force)`)
    await admin.end()
    await rm(folder, { recursive: true, force: true })
  }
})

test('upgrade preserves legacy photos as favourites and mirrors old clients without removing new attachments', async () => {
  const admin = new Pool({ connectionString: testURL })
  const name = 'photo_upgrade_' + crypto.randomUUID().replaceAll('-', '')
  const folder = await migrationsBefore(10)
  await admin.query(`create database "${name}"`)
  const fixtureURL = new URL(testURL!)
  fixtureURL.pathname = '/' + name
  const { db, pool } = connectDatabase(fixtureURL.toString())
  try {
    await migrate(db, { migrationsFolder: folder })
    await pool.query(
      "insert into recovery_lease values (1, clock_timestamp(), clock_timestamp(), 'test-photos')"
    )
    const owner = crypto.randomUUID()
    await pool.query(
      "insert into auth_user (id, name, email) values ($1, 'Photo owner', $2)",
      [owner, owner + '@example.test']
    )
    await pool.query("select set_config('moss.user_id', $1, false)", [owner])
    const tripID = crypto.randomUUID()
    await pool.query(
      "insert into trips (id, owner_id, title, destination) values ($1, $2, 'Photo trip', 'Porto')",
      [tripID, owner]
    )
    const items = [crypto.randomUUID(), crypto.randomUUID()]
    const jpeg = Buffer.from([0xff, 0xd8, 1, 0xff, 0xd9]).toString('base64')
    const photos = [
      { id: crypto.randomUUID(), jpeg },
      { id: crypto.randomUUID(), jpeg }
    ]
    // Legacy UUIDs were only required to be unique inside each plan.
    for (const id of items)
      await pool.query(
        'insert into itinerary_items (id, owner_id, trip_id, title, photos_json) values ($1, $2, $3, $4, $5)',
        [id, owner, tripID, 'Photo walk', JSON.stringify(photos)]
      )
    await migrate(db, { migrationsFolder: './drizzle' })
    const migrated = (
      await pool.query(
        'select * from plan_photos order by item_id, favorite_slot'
      )
    ).rows
    expect(migrated).toHaveLength(4)
    expect(migrated.every((row) => z.uuid().safeParse(row.id).success)).toBe(
      true
    )
    expect(new Set(migrated.map((row) => row.id)).size).toBe(4)
    for (const id of items)
      expect(
        migrated
          .filter((row) => row.item_id === id)
          .map((row) => row.favorite_slot)
      ).toEqual([1, 2])
    const extraID = crypto.randomUUID()
    await pool.query(
      'insert into plan_photos(id, owner_id, trip_id, item_id, jpeg) values ($1, $2, $3, $4, $5)',
      [extraID, owner, tripID, items[0], jpeg]
    )
    await pool.query(
      'update itinerary_items set photos_json = $2 where id = $1',
      [items[0], JSON.stringify([photos[1]])]
    )
    const remaining = (
      await pool.query(
        'select * from plan_photos where item_id = $1 and deleted_at is null',
        [items[0]]
      )
    ).rows
    expect(remaining).toHaveLength(2)
    expect(remaining.map((row) => row.id)).toContain(extraID)
    // Unrelated plan edits cannot resurrect an attachment removed in a new client.
    await pool.query(
      'update plan_photos set deleted_at = clock_timestamp() where id = $1',
      [extraID]
    )
    await pool.query(
      "update itinerary_items set title = 'New title' where id = $1",
      [items[0]]
    )
    expect(
      (
        await pool.query('select deleted_at from plan_photos where id = $1', [
          extraID
        ])
      ).rows[0].deleted_at
    ).not.toBeNull()
  } finally {
    await pool.end()
    await admin.query(`drop database "${name}" with (force)`)
    await admin.end()
    await rm(folder, { recursive: true, force: true })
  }
})
