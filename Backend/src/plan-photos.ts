import { z } from 'zod'

const photos = z
  .array(
    z
      .object({
        id: z.uuid(),
        jpeg: z
          .string()
          .max(160_000)
          .regex(/^[A-Za-z0-9+/]+={0,2}$/)
          .refine((value) => {
            const bytes = Buffer.from(value, 'base64')
            return (
              bytes.length > 4 &&
              bytes.length <= 120_000 &&
              bytes.toString('base64') === value &&
              bytes[0] === 0xff &&
              bytes[1] === 0xd8 &&
              bytes[bytes.length - 2] === 0xff &&
              bytes[bytes.length - 1] === 0xd9
            )
          })
      })
      .strict()
  )
  .max(3)
  .refine(
    (items) =>
      new Set(items.map((item) => item.id.toLowerCase())).size === items.length
  )

export function validatePlanPhotos(value: unknown): boolean {
  if (value === null) return true
  if (typeof value !== 'string' || Buffer.byteLength(value) > 500_000)
    return false
  try {
    return photos.safeParse(JSON.parse(value)).success
  } catch {
    return false
  }
}

// New clients upload one bounded JPEG per CRUD request, with no per-plan count cap.
const photoChange = z
  .object({
    item_id: z.uuid().optional(),
    trip_id: z.uuid().optional(),
    jpeg: z
      .string()
      .max(160_000)
      .regex(/^[A-Za-z0-9+/]+={0,2}$/)
      .refine((value) => {
        const bytes = Buffer.from(value, 'base64')
        return (
          bytes.length > 4 &&
          bytes.length <= 120_000 &&
          bytes.toString('base64') === value &&
          bytes[0] === 0xff &&
          bytes[1] === 0xd8 &&
          bytes[bytes.length - 2] === 0xff &&
          bytes[bytes.length - 1] === 0xd9
        )
      })
      .optional(),
    favorite_slot: z
      .union([z.number().int().min(1).max(3), z.enum(['1', '2', '3'])])
      .nullable()
      .optional(),
    deleted_at: z.iso.datetime({ offset: true }).nullable().optional(),
    id: z.string().optional(),
    owner_id: z.string().optional(),
    created_at: z.string().optional(),
    updated_at: z.string().optional()
  })
  .strict()

export function validatePlanPhotoChange(
  value: unknown,
  operation: string
): boolean {
  const result = photoChange.safeParse(value)
  return (
    result.success &&
    (operation !== 'put' ||
      (result.data.item_id !== undefined &&
        result.data.trip_id !== undefined &&
        result.data.jpeg !== undefined))
  )
}
