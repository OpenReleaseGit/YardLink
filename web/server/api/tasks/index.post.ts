import { z } from 'zod'
import { requireDriver } from '../../utils/session'
import { createManualTask } from '../../services/tasks'

const schema = z.object({
  text: z.string().trim().min(1, 'Paste the work first.').max(8000),
  /** The work as pasted, when `text` is ChatGPT's formatting of it; kept to revert to. */
  original: z.string().trim().max(8000).optional(),
})

/** Add the driver's own work instructions; each paragraph becomes a step. */
export default defineEventHandler(async (event) => {
  const auth = await requireDriver(event)
  const body = await readValidatedJson(event, schema)
  return { task: await createManualTask(useDb(), auth, body.text, body.original) }
})
