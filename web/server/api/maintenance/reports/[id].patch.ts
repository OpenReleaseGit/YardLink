import { updateMaintenanceReport } from '../../../services/maintenance'
import { maintenanceReportSchema, newMaintenanceReport } from '../../../utils/maintenance-body'
import { requireDriver } from '../../../utils/session'

/** Edit the driver's own inspection, the same day, before any repair work on it. */
export default defineEventHandler(async (event) => {
  const auth = await requireDriver(event)
  const id = getRouterParam(event, 'id')
  if (!id) throw createError({ statusCode: 400, statusMessage: 'Report id is required.' })
  const body = await readValidatedJson(event, maintenanceReportSchema)
  return updateMaintenanceReport(useDb(), auth, id, newMaintenanceReport(body))
})
