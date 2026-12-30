import { z } from 'zod'
import { INSPECTION_TYPES, MAINTENANCE_SEVERITIES } from '#shared/utils/maintenance'
import { normalizeVin } from '#shared/utils/time-card'
import type { NewMaintenanceReport } from '../services/maintenance'

/**
 * What the phone sends to file an inspection or to edit one the same day.
 * The truck is named by its VIN, read the way account settings reads it.
 */
const blank = (max: number) => z.string().trim().max(max).nullish().transform(v => v || null)

const defectSchema = z.object({
  itemId: z.string().min(3).max(80),
  position: blank(80),
  defect: z.string().trim().min(2, 'Describe the defect.').max(240),
  severity: z.enum(MAINTENANCE_SEVERITIES),
  notes: blank(1000),
  photoIds: z.array(z.string().uuid()).max(12).default([]),
})

export const maintenanceReportSchema = z.object({
  /** Made by the phone, so a send that lost its answer can be retried safely. */
  id: z.string().uuid().optional(),
  inspectionType: z.enum(INSPECTION_TYPES),
  inspectedAt: z.string().datetime({ offset: true }).optional(),
  truckVin: z.string().max(40).nullish()
    .transform(v => normalizeVin(v) || null)
    .refine(v => !v || (v.length >= 6 && v.length <= 17), 'Enter the truck VIN (6 to 17 letters and numbers).'),
  chassisNumber: blank(40),
  containerNumber: blank(40),
  odometer: z.number().int().min(0).max(9_999_999).nullish(),
  locationText: blank(200),
  latitude: z.number().min(-90).max(90).nullish(),
  longitude: z.number().min(-180).max(180).nullish(),
  zonesChecked: z.array(z.string().max(40)).max(40).default([]),
  safeToOperate: z.boolean(),
  signatureName: z.string().trim().min(2, 'Sign with your name.').max(120),
  notes: blank(2000),
  reportPhotoIds: z.array(z.string().uuid()).max(12).default([]),
  defects: z.array(defectSchema).max(80).default([]),
}).refine(body => body.truckVin || body.chassisNumber || body.containerNumber, {
  message: 'Enter the truck VIN or the chassis number.',
  path: ['truckVin'],
})

export function newMaintenanceReport(body: z.infer<typeof maintenanceReportSchema>): NewMaintenanceReport {
  return {
    id: body.id,
    inspectionType: body.inspectionType,
    inspectedAt: body.inspectedAt ? new Date(body.inspectedAt) : new Date(),
    truckVin: body.truckVin,
    chassisNumber: body.chassisNumber?.toUpperCase() ?? null,
    containerNumber: body.containerNumber?.toUpperCase() ?? null,
    odometer: body.odometer ?? null,
    locationText: body.locationText,
    latitude: body.latitude ?? null,
    longitude: body.longitude ?? null,
    zonesChecked: body.zonesChecked,
    safeToOperate: body.safeToOperate,
    signatureName: body.signatureName,
    notes: body.notes,
    reportPhotoIds: body.reportPhotoIds,
    defects: body.defects.map(d => ({
      itemId: d.itemId,
      position: d.position,
      defect: d.defect,
      severity: d.severity,
      notes: d.notes,
      photoIds: d.photoIds,
    })),
  }
}
