// A PowerSync client standing in for one phone: it syncs through the real
// PowerSync service with tokens from the real API and uploads exactly as the
// app's APIConnector does (`POST /api/sync/upload` with table, id, op, data).
import { Worker } from 'node:worker_threads'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import {
  PowerSyncDatabase,
  Schema,
  Table,
  column,
  type AbstractPowerSyncDatabase,
  type PowerSyncBackendConnector
} from '@powersync/node'
import type { Account, Stack } from '../stack'

const schema = new Schema({
  profiles: new Table({ display_name: column.text }),
  trips: new Table({
    owner_id: column.text,
    title: column.text,
    destination: column.text,
    starts_at: column.text,
    ends_at: column.text,
    notes: column.text,
    created_at: column.text,
    updated_at: column.text,
    deleted_at: column.text
  }),
  itinerary_items: new Table({
    owner_id: column.text,
    trip_id: column.text,
    kind: column.text,
    title: column.text,
    starts_at: column.text,
    sort_order: column.integer,
    visited_at: column.text,
    updated_at: column.text,
    deleted_at: column.text
  }),
  trip_creation_quotas: new Table({
    lifetime_count: column.integer,
    updated_at: column.text
  }),
  trip_members: new Table({
    trip_id: column.text,
    user_id: column.text,
    role: column.text
  })
})

/** The codes the app's queue acknowledges instead of retrying, read from the app. */
export const appPermanentRejectionCodes: Set<string> = (() => {
  const source = readFileSync(
    new URL('../../../Moss/Sync/SyncAppConfiguration.swift', import.meta.url),
    'utf8'
  )
  const list = /permanentRejectionCodes: Set<String> = \[([^\]]*)\]/.exec(
    source
  )
  if (!list) throw new Error('permanentRejectionCodes not found in the app')
  return new Set([...list[1]!.matchAll(/"([^"]+)"/g)].map((match) => match[1]!))
})()

export type Rejection = { status: number; code: string }

export type Device = {
  db: AbstractPowerSyncDatabase
  /** Every upload the API refused, in order. */
  rejections: Rejection[]
  connect(): Promise<void>
  disconnect(): Promise<void>
  close(): Promise<void>
  /** Polls a query until `accept` returns true. */
  waitFor<T>(
    sql: string,
    params: unknown[],
    accept: (rows: T[]) => boolean,
    timeoutMs?: number
  ): Promise<T[]>
  /** Resolves once the upload queue is empty. */
  drained(timeoutMs?: number): Promise<void>
}

export async function api(
  stack: Stack,
  path: string,
  token: string,
  body?: unknown
) {
  const response = await fetch(stack.apiURL + path, {
    method: body === undefined ? 'GET' : 'POST',
    headers: {
      authorization: 'Bearer ' + token,
      'content-type': 'application/json'
    },
    ...(body === undefined ? {} : { body: JSON.stringify(body) })
  })
  const text = await response.text()
  return {
    status: response.status,
    body: (text ? JSON.parse(text) : null) as Record<string, unknown> | null
  }
}

export function device(
  stack: Stack,
  account: Account,
  directory: string,
  name: string
): Device {
  const rejections: Rejection[] = []
  const db = new PowerSyncDatabase({
    schema,
    database: {
      dbFilename: join(directory, `${name}.sqlite`),
      implementation: { type: 'node:sqlite' },
      openWorker: (_url, options) =>
        new Worker(
          new URL(
            '../../scripts/verification/powersync-worker.ts',
            import.meta.url
          ),
          options
        )
    }
  })
  const connector: PowerSyncBackendConnector = {
    async fetchCredentials() {
      const response = await api(stack, '/api/auth/token', account.token)
      if (response.status !== 200)
        throw new Error(`Sync token refused with ${response.status}`)
      return { endpoint: stack.syncURL, token: String(response.body!.token) }
    },
    async uploadData(database) {
      const batch = await database.getCrudBatch()
      if (!batch) return
      for (const entry of batch.crud) {
        const response = await api(stack, '/api/sync/upload', account.token, {
          table: entry.table,
          id: entry.id.toLowerCase(),
          op: entry.op.toLowerCase(),
          data: entry.opData ?? {}
        })
        if (response.status === 200) continue
        const code = String(response.body?.code ?? '')
        rejections.push({ status: response.status, code })
        // Same rule as APIConnector: acknowledge only permanent refusals.
        if (!appPermanentRejectionCodes.has(code))
          throw new Error(`Upload refused with ${response.status} ${code}`)
      }
      await batch.complete()
    }
  }
  const waitFor: Device['waitFor'] = async (
    sql,
    params,
    accept,
    timeoutMs = 20_000
  ) => {
    const deadline = Date.now() + timeoutMs
    let rows: never[] = []
    while (Date.now() < deadline) {
      rows = (await db.getAll(sql, params)) as never[]
      if (accept(rows)) return rows
      await Bun.sleep(100)
    }
    throw new Error(
      `${name}: timed out waiting for ${sql} → ${JSON.stringify(rows)}`
    )
  }
  return {
    db,
    rejections,
    connect: () =>
      db.connect(connector, { crudUploadThrottleMs: 50, retryDelayMs: 200 }),
    disconnect: () => db.disconnect(),
    close: () => db.close(),
    waitFor,
    async drained(timeoutMs = 20_000) {
      const deadline = Date.now() + timeoutMs
      while (Date.now() < deadline) {
        if (!(await db.getNextCrudTransaction()) && !(await db.getCrudBatch()))
          return
        await Bun.sleep(100)
      }
      throw new Error(`${name}: upload queue did not drain`)
    }
  }
}
