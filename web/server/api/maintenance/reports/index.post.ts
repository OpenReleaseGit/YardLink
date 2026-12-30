import { createMaintenanceReport } from '../../../services/maintenance'
import { maintenanceReportSchema, newMaintenanceReport } from '../../../utils/maintenance-body'
import { requireDriver } from '../../../utils/session'

/** File an inspection. With defects, it opens a ticket and tells dispatch. */
export default defineEventHandler(async (event) => {
  const auth = await requireDriver(event)
  const body = await readValidatedJson(event, maintenanceReportSchema)
  const detail = await createMaintenanceReport(useDb(), auth, newMaintenanceReport(body))
  setResponseStatus(event, 201)
  return detail
})
