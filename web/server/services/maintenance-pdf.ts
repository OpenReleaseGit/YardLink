import type { PDFFont, PDFImage, PDFPage, RGB } from 'pdf-lib'
import { PDFDocument, rgb, StandardFonts } from 'pdf-lib'
import {
  DEFECT_STATUS_LABELS,
  type DefectStatus,
  formatMaintenanceMoment,
  INSPECTION_CATALOG,
  type MaintenanceSeverity,
  SEVERITY_LABELS,
  TICKET_STATUS_LABELS,
  type TicketStatus,
} from '#shared/utils/maintenance'

/**
 * The maintenance report as a printable PDF, in black and white so it
 * prints and copies cleanly: everything on the first page (who, which
 * truck, every defect and where its repair stands, the driver's
 * certification), then one page per photo, as large as the page allows,
 * each captioned with the defect it shows. Built from the same detail the
 * app shows, so the paper and the screen never disagree.
 *
 * Nothing here touches the database or Nitro: the caller passes the
 * report and a way to read each photo, so it can be rendered in tests.
 */

export interface MaintenancePdfInput {
  report: {
    number: string
    status: TicketStatus
    inspectionTypeLabel: string
    inspectedAt: string
    driverName: string
    truckVin: string | null
    chassisNumber: string | null
    containerNumber: string | null
    odometer: number | null
    locationText: string | null
    zonesChecked: string[]
    safeToOperate: boolean
    signatureName: string
    certifiedAt: string
    notes: string | null
    closedAt: string | null
  }
  defects: Array<{
    id: string
    number: number
    zoneId: string
    zoneLabel: string
    itemLabel: string
    position: string | null
    defect: string
    severity: MaintenanceSeverity
    notes: string | null
    status: DefectStatus
    reopenCount: number
    reportedPhotoIds: string[]
  }>
  updates: Array<{
    defectId: string | null
    defectNumber: number | null
    action: string
    actionLabel: string
    note: string | null
    actorName: string
    actorRole: string
    createdAt: string
    photoIds: string[]
  }>
  reportPhotoIds: string[]
  companyName: string | null
  usdotNumber?: string | null
  timeZone: string
}

export type PhotoLoader = (id: string) => Promise<{ bytes: Uint8Array, mimeType: string } | null>

/* ---------- Look ---------- */

const PAGE_W = 612
const PAGE_H = 792
const MARGIN = 36
const CONTENT_W = PAGE_W - MARGIN * 2
const FOOTER_H = 24

const BLACK = rgb(0, 0, 0)
const INK = rgb(0.13, 0.13, 0.13)
const GRAY = rgb(0.4, 0.4, 0.4)
const RULE = rgb(0.72, 0.72, 0.72)
const SHADE = rgb(0.93, 0.93, 0.93)
const WHITE = rgb(1, 1, 1)

/* ---------- Text ---------- */

const PUNCTUATION: Record<string, string> = {
  '‐': '-', '‑': '-', '‒': '-', '–': '-', '—': '-', '―': '-',
  '‘': '\'', '’': '\'', '“': '"', '”': '"', '…': '...', '\u00A0': ' ',
  '•': '-', '→': '->', '−': '-',
}

/** Helvetica is WinAnsi: fold punctuation, drop emoji and anything else it cannot draw. */
export function pdfSafe(text: string | null | undefined): string {
  if (!text) return ''
  return text
    .replace(/[\u00A0‐-―‘’“”•…→−]/g, ch => PUNCTUATION[ch] ?? ' ')
    .replace(/[^\x20-\x7E¡-ÿ\n]/g, '')
    .replace(/[ \t]+/g, ' ')
    .trim()
}

function wrap(text: string, font: PDFFont, size: number, width: number): string[] {
  const out: string[] = []
  for (const paragraph of pdfSafe(text).split('\n')) {
    const words = paragraph.split(' ').filter(Boolean)
    let line = ''
    for (const word of words) {
      const next = line ? `${line} ${word}` : word
      if (font.widthOfTextAtSize(next, size) <= width) {
        line = next
        continue
      }
      if (line) out.push(line)
      // A single word wider than the column is cut to fit.
      let rest = word
      while (font.widthOfTextAtSize(rest, size) > width && rest.length > 1) {
        let cut = rest.length - 1
        while (cut > 1 && font.widthOfTextAtSize(rest.slice(0, cut), size) > width) cut--
        out.push(rest.slice(0, cut))
        rest = rest.slice(cut)
      }
      line = rest
    }
    if (line || !words.length) out.push(line)
  }
  return out
}

function fit(text: string, font: PDFFont, size: number, width: number): string {
  let value = pdfSafe(text)
  if (font.widthOfTextAtSize(value, size) <= width) return value
  while (value.length > 1 && font.widthOfTextAtSize(`${value}...`, size) > width) value = value.slice(0, -1)
  return `${value}...`
}

/** The largest size from `size` down to `min` at which the text fits; truncated below that. */
function fitSize(text: string, font: PDFFont, size: number, min: number, width: number): { text: string, size: number } {
  const safe = pdfSafe(text)
  for (let s = size; s >= min; s -= 0.5) {
    if (font.widthOfTextAtSize(safe, s) <= width) return { text: safe, size: s }
  }
  return { text: fit(safe, font, min, width), size: min }
}

/* ---------- Builder ---------- */

interface PhotoRef {
  id: string
  /** "Defect #3", "Defect #3 - Repaired" or "Unit". */
  title: string
  /** What the photo shows: the part and the problem. */
  detail: string
}

export async function buildMaintenancePdf(input: MaintenancePdfInput, loadPhoto: PhotoLoader): Promise<Uint8Array> {
  const pdf = await PDFDocument.create()
  pdf.setTitle(`Maintenance Report ${input.report.number}`)
  pdf.setSubject('Driver Vehicle Inspection Report and repair ticket')
  pdf.setAuthor(pdfSafe(input.report.driverName))
  pdf.setCreator('Yard Link')
  pdf.setCreationDate(new Date())

  const font = await pdf.embedFont(StandardFonts.Helvetica)
  const bold = await pdf.embedFont(StandardFonts.HelveticaBold)
  const italic = await pdf.embedFont(StandardFonts.HelveticaOblique)

  const r = input.report
  const tz = input.timeZone
  const when = (iso: string, year = true) => pdfSafe(formatMaintenanceMoment(iso, tz, year))

  async function image(id: string): Promise<PDFImage | null> {
    try {
      const photo = await loadPhoto(id)
      if (!photo) return null
      if (photo.mimeType === 'image/png') return await pdf.embedPng(photo.bytes)
      if (photo.mimeType === 'image/jpeg' || photo.mimeType === 'image/jpg') return await pdf.embedJpg(photo.bytes)
    }
    catch {
      return null
    }
    return null
  }

  let page!: PDFPage
  let y = 0
  const pages: PDFPage[] = []

  function newPage(title?: string) {
    page = pdf.addPage([PAGE_W, PAGE_H])
    pages.push(page)
    y = PAGE_H - MARGIN
    if (title) {
      text(title, MARGIN, y - 10, 10, bold, BLACK)
      page.drawLine({ start: { x: MARGIN, y: y - 16 }, end: { x: PAGE_W - MARGIN, y: y - 16 }, thickness: 1, color: BLACK })
      y -= 30
    }
  }

  /** Starts a new page when `height` more would run into the footer. */
  function ensure(height: number): boolean {
    if (y - height < MARGIN + FOOTER_H) {
      newPage(`${r.number} - continued`)
      return true
    }
    return false
  }

  function text(value: string, x: number, at: number, size: number, f: PDFFont = font, color: RGB = INK) {
    const safe = pdfSafe(value)
    if (safe) page.drawText(safe, { x, y: at, size, font: f, color })
  }

  function label(value: string, x: number, at: number) {
    text(value.toUpperCase(), x, at, 6.5, bold, GRAY)
  }

  function rule(at: number, thickness = 0.5, color: RGB = RULE) {
    page.drawLine({ start: { x: MARGIN, y: at }, end: { x: PAGE_W - MARGIN, y: at }, thickness, color })
  }

  /* ---- Photos, numbered in page order ---- */
  const photoRefs: PhotoRef[] = []
  for (const d of input.defects) {
    const part = [d.itemLabel, d.position].filter(Boolean).join(' - ')
    d.reportedPhotoIds.forEach(id => photoRefs.push({ id, title: `Defect #${d.number}`, detail: `${part}: ${d.defect}` }))
    input.updates
      .filter(u => u.defectId === d.id && u.action !== 'REPORTED')
      .forEach(u => u.photoIds.forEach(id => photoRefs.push({ id, title: `Defect #${d.number} - ${u.actionLabel}`, detail: `${part}: ${d.defect}` })))
  }
  input.reportPhotoIds.forEach(id => photoRefs.push({ id, title: 'Unit', detail: 'Photo of the unit' }))
  const photoNumbers = new Map<number, number[]>()
  photoRefs.forEach((ref, i) => {
    const n = Number(/^Defect #(\d+)/.exec(ref.title)?.[1] ?? 0)
    photoNumbers.set(n, [...(photoNumbers.get(n) ?? []), i + 1])
  })

  newPage()

  /* ---- Header ---- */
  text(`${r.inspectionTypeLabel} - Maintenance report`.toUpperCase(), MARGIN, y - 8, 7.5, bold, GRAY)
  text(r.number, MARGIN, y - 30, 20, bold, BLACK)
  const company = [input.companyName, input.usdotNumber ? `USDOT ${input.usdotNumber}` : null].filter(Boolean).join('  -  ')
  if (company) {
    const c = fit(company, font, 8, 280)
    text(c, PAGE_W - MARGIN - font.widthOfTextAtSize(c, 8), y - 8, 8, font, INK)
  }
  const statusText = pdfSafe(TICKET_STATUS_LABELS[r.status] ?? r.status).toUpperCase()
  const statusW = bold.widthOfTextAtSize(statusText, 9) + 16
  page.drawRectangle({ x: PAGE_W - MARGIN - statusW, y: y - 33, width: statusW, height: 17, borderColor: BLACK, borderWidth: 1.2 })
  text(statusText, PAGE_W - MARGIN - statusW + 8, y - 27.5, 9, bold, BLACK)
  y -= 42
  rule(y, 1.5, BLACK)
  y -= 4

  /* ---- Facts: a ruled grid, four across ---- */
  const facts: Array<[string, string]> = [
    ['Date and time', when(r.inspectedAt)],
    ['Driver', r.driverName],
    ['Truck VIN', r.truckVin ?? '-'],
    ['Odometer', r.odometer != null ? `${r.odometer.toLocaleString('en-US')} mi` : '-'],
    ['Chassis', r.chassisNumber ?? '-'],
    ['Container', r.containerNumber ?? '-'],
    ['Location', r.locationText ?? '-'],
    ['Areas inspected', `${r.zonesChecked.length} of ${INSPECTION_CATALOG.filter(z => z.unit !== 'CONTAINER' || r.containerNumber).length}`],
  ]
  const colW = CONTENT_W / 4
  const cellH = 26
  facts.forEach(([name, value], i) => {
    const cx = MARGIN + (i % 4) * colW
    const top = y - Math.floor(i / 4) * cellH
    label(name, cx + 6, top - 9)
    const v = fitSize(value, bold, 9.5, 6.5, colW - 12)
    text(v.text, cx + 6, top - 21, v.size, bold, BLACK)
    if (i % 4) page.drawLine({ start: { x: cx, y: top - 2 }, end: { x: cx, y: top - cellH + 2 }, thickness: 0.5, color: RULE })
  })
  rule(y - cellH)
  y -= cellH * 2
  rule(y, 1, BLACK)
  y -= 16

  /* ---- Safety line ---- */
  const verified = input.defects.filter(d => d.status === 'VERIFIED').length
  const oos = input.defects.filter(d => d.severity === 'OOS' && d.status !== 'VERIFIED').length
  const safeNow = r.safeToOperate || (input.defects.length > 0 && verified === input.defects.length)
  const verdict = safeNow ? 'SAFE TO OPERATE' : 'NOT SAFE TO OPERATE'
  text(verdict, MARGIN, y, 11, bold, BLACK)
  const safeDetail = input.defects.length === 0
    ? 'No defects found.'
    : `${input.defects.length} ${input.defects.length === 1 ? 'defect' : 'defects'} - ${verified} fixed${oos ? ` - ${oos} out-of-service open` : ''}.`
  text(safeDetail, MARGIN + bold.widthOfTextAtSize(verdict, 11) + 10, y + 0.5, 8.5, font, INK)
  y -= 14

  /* ---- Defect table ---- */
  const cols = [
    { title: '#', w: 18 },
    { title: 'Part', w: 128 },
    { title: 'Problem', w: 178 },
    { title: 'Severity', w: 58 },
    { title: 'Status', w: 60 },
    { title: 'Last update', w: 98 },
  ]
  const colX: number[] = []
  cols.reduce((x, c) => {
    colX.push(x)
    return x + c.w
  }, MARGIN)

  function tableHeader() {
    page.drawRectangle({ x: MARGIN, y: y - 15, width: CONTENT_W, height: 15, color: BLACK })
    cols.forEach((c, i) => text(c.title.toUpperCase(), colX[i]! + 4, y - 10.5, 6.8, bold, WHITE))
    y -= 15
  }

  if (input.defects.length) {
    tableHeader()
    input.defects.forEach((d, index) => {
      const part = wrap([d.itemLabel, d.position].filter(Boolean).join(' - '), bold, 8, cols[1]!.w - 8)
      const zone = fit(d.zoneLabel, font, 6.8, cols[1]!.w - 8)
      const photos = photoNumbers.get(d.number) ?? []
      const photoLine = photos.length
        ? `${photos.length === 1 ? 'Photo' : 'Photos'} ${photos.length === 1 ? photos[0] : `${photos[0]}-${photos.at(-1)}`}`
        : ''
      const problem = wrap(d.defect, font, 8, cols[2]!.w - 8)
      const note = d.notes ? wrap(`"${pdfSafe(d.notes)}"`, italic, 7.3, cols[2]!.w - 8).slice(0, 3) : []
      const last = [...input.updates].reverse().find(u => u.defectId === d.id && u.action !== 'REPORTED')
      const leftLines = part.length + 1 + (photoLine ? 1 : 0)
      const midLines = problem.length + note.length * 0.92
      const rowH = Math.max(24, 9 + Math.max(leftLines, midLines) * 9.2)

      if (ensure(rowH + 2)) tableHeader()
      if (index % 2 === 1) page.drawRectangle({ x: MARGIN, y: y - rowH, width: CONTENT_W, height: rowH, color: SHADE })

      const top = y - 10.5
      text(String(d.number), colX[0]! + 4, top, 8.5, bold, BLACK)
      part.forEach((line, i) => text(line, colX[1]! + 4, top - i * 9.2, 8, bold, BLACK))
      text(zone, colX[1]! + 4, top - part.length * 9.2, 6.8, font, GRAY)
      if (photoLine) text(photoLine, colX[1]! + 4, top - (part.length + 1) * 9.2, 6.8, bold, GRAY)
      problem.forEach((line, i) => text(line, colX[2]! + 4, top - i * 9.2, 8, font, INK))
      note.forEach((line, i) => text(line, colX[2]! + 4, top - problem.length * 9.2 - i * 8.5, 7.3, italic, GRAY))
      const severity = SEVERITY_LABELS[d.severity]
      text(fitSize(severity, d.severity === 'OOS' ? bold : font, 8, 6, cols[3]!.w - 6).text, colX[3]! + 4, top, 8, d.severity === 'OOS' ? bold : font, BLACK)
      text(fitSize(DEFECT_STATUS_LABELS[d.status], bold, 8, 6, cols[4]!.w - 6).text, colX[4]! + 4, top, 8, bold, BLACK)
      if (d.reopenCount > 0) text(`Sent back ${d.reopenCount}x`, colX[4]! + 4, top - 9.2, 6.8, font, GRAY)
      text(fit(last?.actionLabel ?? 'Reported', bold, 7.5, cols[5]!.w - 6), colX[5]! + 4, top, 7.5, bold, BLACK)
      text(fit(when(last?.createdAt ?? r.inspectedAt, false), font, 7, cols[5]!.w - 6), colX[5]! + 4, top - 9.2, 7, font, GRAY)
      y -= rowH
      rule(y)
    })
    rule(y, 1, BLACK)
    y -= 16
  }
  else {
    page.drawRectangle({ x: MARGIN, y: y - 30, width: CONTENT_W, height: 30, borderColor: BLACK, borderWidth: 0.8 })
    text('No defects found', MARGIN + 10, y - 13, 10, bold, BLACK)
    text('Every area inspected is in good order.', MARGIN + 10, y - 24, 8, font, INK)
    y -= 44
  }

  /* ---- Notes and photo index ---- */
  if (r.notes) {
    const lines = wrap(r.notes, font, 8.5, CONTENT_W).slice(0, 4)
    ensure(18 + lines.length * 11)
    label('Driver notes', MARGIN, y)
    lines.forEach((line, i) => text(line, MARGIN, y - 11 - i * 11, 8.5, font, INK))
    y -= 20 + lines.length * 11
  }
  if (photoRefs.length) {
    ensure(18)
    label('Photos', MARGIN, y)
    const first = pages.length + 1
    text(`${photoRefs.length} ${photoRefs.length === 1 ? 'photo' : 'photos'}, one per page: ${photoRefs.length === 1 ? `page ${first}` : `pages ${first}-${first + photoRefs.length - 1}`}.`, MARGIN + 34, y, 8, font, INK)
    y -= 18
  }

  /* ---- Signatures ---- */
  ensure(58)
  rule(y, 1, BLACK)
  y -= 13
  const half = (CONTENT_W - 16) / 2
  label('Driver certification - 49 CFR 396.11', MARGIN, y)
  const driverLine = input.defects.length
    ? (r.safeToOperate ? 'Defects listed; certified safe to operate.' : 'Defects listed; certified NOT safe to operate.')
    : 'No defects that would affect safe operation.'
  text(driverLine, MARGIN, y - 11, 7.5, font, INK)
  text(r.signatureName, MARGIN, y - 29, 14, italic, BLACK)
  page.drawLine({ start: { x: MARGIN, y: y - 33 }, end: { x: MARGIN + half - 20, y: y - 33 }, thickness: 0.5, color: GRAY })
  text(when(r.certifiedAt), MARGIN, y - 42, 7, font, GRAY)

  const rx = MARGIN + half + 16
  label('Repairs', rx, y)
  if (!input.defects.length) {
    text('No repairs needed.', rx, y - 11, 7.5, font, INK)
  }
  else if (verified === input.defects.length) {
    text('All defects fixed.', rx, y - 11, 7.5, bold, BLACK)
    if (r.closedAt) text(`Closed ${when(r.closedAt)}`, rx, y - 42, 7, font, GRAY)
  }
  else {
    wrap(`${input.defects.length - verified} of ${input.defects.length} repairs still open. Do not dispatch with an open out-of-service defect.`, bold, 7.5, half)
      .slice(0, 2)
      .forEach((line, i) => text(line, rx, y - 11 - i * 9.5, 7.5, bold, BLACK))
  }
  y -= 48

  /* ---- One page per photo, as large as the page allows ---- */
  for (const [i, ref] of photoRefs.entries()) {
    newPage(`${r.number} - Photo ${i + 1} of ${photoRefs.length} - ${ref.title}`)
    const caption = wrap(ref.detail, font, 9, CONTENT_W).slice(0, 2)
    caption.forEach((line, n) => text(line, MARGIN, y - n * 11, 9, font, INK))
    y -= caption.length * 11 + 8
    const boxH = y - (MARGIN + FOOTER_H)
    const img = await image(ref.id)
    if (img) {
      const scale = Math.min(CONTENT_W / img.width, boxH / img.height)
      const w = img.width * scale
      const h = img.height * scale
      page.drawImage(img, { x: MARGIN + (CONTENT_W - w) / 2, y: y - h, width: w, height: h })
      page.drawRectangle({ x: MARGIN + (CONTENT_W - w) / 2, y: y - h, width: w, height: h, borderColor: BLACK, borderWidth: 0.5 })
    }
    else {
      page.drawRectangle({ x: MARGIN, y: y - 60, width: CONTENT_W, height: 60, borderColor: RULE, borderWidth: 0.8 })
      text('This photo could not be included.', MARGIN + 10, y - 34, 9, font, GRAY)
    }
  }

  /* ---- Footers ---- */
  const generated = when(new Date().toISOString())
  pages.forEach((p, i) => {
    p.drawLine({ start: { x: MARGIN, y: MARGIN + 6 }, end: { x: PAGE_W - MARGIN, y: MARGIN + 6 }, thickness: 0.5, color: RULE })
    const left = pdfSafe(`${r.number} - ${input.companyName || 'Yard Link'} - generated ${generated}`)
    p.drawText(left, { x: MARGIN, y: MARGIN - 5, size: 7, font, color: GRAY })
    const right = `Page ${i + 1} of ${pages.length}`
    p.drawText(right, { x: PAGE_W - MARGIN - font.widthOfTextAtSize(right, 7), y: MARGIN - 5, size: 7, font, color: GRAY })
  })

  return pdf.save()
}

export function maintenancePdfFileName(number: string, inspectedAt: string): string {
  return `${number} ${inspectedAt.slice(0, 10)} Maintenance Report.pdf`
}
