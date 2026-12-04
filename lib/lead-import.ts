// Shared types, constants and normalizers for CSV / Excel lead import.
// No server-only imports — safe to use in both API routes and client components.
//
// The importer is mapping-driven and niche-agnostic: the caller supplies a
// mapping of standard field → the source column header, and EVERY source column
// that isn't mapped to a standard field is preserved verbatim in `customFields`.
// This lets any sheet (real estate / hospitality / D2C / …) import without loss.

export const TEMPLATE_HEADERS = [
  'Client Name', 'Phone', 'Email', 'Lead Source', 'Location', 'Budget', 'Property Type', 'Timeline', 'Notes',
] as const

// Standard internal fields a column can be mapped to.
export type InternalField =
  | 'name' | 'phone' | 'email' | 'source' | 'city' | 'budget' | 'propertyType' | 'timeline' | 'notes'

// Mapping: internal field → the original header in the uploaded file ('' = unmapped).
export type FieldMapping = Partial<Record<InternalField, string>>

export type PreviewStatus = 'new' | 'duplicate_phone' | 'duplicate_name_email' | 'error'

export interface ParsedLead {
  name: string
  phone: string | null
  email: string | null
  source: string | null
  city: string | null
  budgetMin: number | null
  budgetMax: number | null
  propertyType: string | null
  timeline: string | null
  notes: string | null
  customFields: Record<string, string>
}

export interface PreviewRow {
  rowIndex: number
  raw: Record<string, string>
  parsed: ParsedLead
  status: PreviewStatus
  errors: string[]
  duplicateId?: string
  duplicateReason?: string
}

export interface PreviewStats {
  total: number
  new: number
  duplicates: number
  errors: number
}

// ─── Normalizers ──────────────────────────────────────────────────────────────

export function normalizePhone(raw: string): { e164: string | null; error: string | null } {
  if (!raw?.trim()) return { e164: null, error: null }   // phone is optional now
  const digits = raw.replace(/\D/g, '')
  if (digits.length === 10)                              return { e164: `+91${digits}`, error: null }
  if (digits.length === 11 && digits.startsWith('0'))   return { e164: `+91${digits.slice(1)}`, error: null }
  if (digits.length === 12 && digits.startsWith('91'))  return { e164: `+${digits}`, error: null }
  if (digits.length === 13 && digits.startsWith('091')) return { e164: `+91${digits.slice(3)}`, error: null }
  if (digits.length >= 8 && digits.length <= 15)        return { e164: raw.trim().startsWith('+') ? `+${digits}` : `+${digits}`, error: null }
  return { e164: null, error: `Invalid phone "${raw.slice(0, 20)}"` }
}

export function parseBudget(raw: string): { min: number | null; max: number | null; error: string | null } {
  if (!raw?.trim()) return { min: null, max: null, error: null }

  const toRupees = (s: string): number | null => {
    const cleaned = s.trim().toLowerCase().replace(/,/g, '').replace(/\s+/g, '')
    const m = cleaned.match(/^([\d.]+)(cr|l|k)?$/)
    if (!m) return null
    const n = parseFloat(m[1])
    if (isNaN(n)) return null
    if (m[2] === 'cr') return Math.round(n * 10_000_000)
    if (m[2] === 'l')  return Math.round(n * 100_000)
    if (m[2] === 'k')  return Math.round(n * 1_000)
    return Math.round(n)
  }

  const rangeMatch = raw.trim().match(/^([\d.,]+\s*(?:cr|l|k)?)\s*[-–to]\s*([\d.,]+\s*(?:cr|l|k)?)$/i)
  if (rangeMatch) {
    const mn = toRupees(rangeMatch[1])
    const mx = toRupees(rangeMatch[2])
    if (mn !== null && mx !== null) return { min: mn, max: mx, error: null }
  }

  const single = toRupees(raw.trim())
  if (single !== null) return { min: null, max: single, error: null }

  return { min: null, max: null, error: null }   // non-numeric budget → keep as custom field, don't error
}

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/

// Custom-field mapping: canonical key (e.g. 'contact_person') → source column header.
export type CustomMapping = Record<string, string>

/**
 * Parse one raw row against a field mapping.
 * - Standard fields are read from the mapped source columns.
 * - Niche custom fields (via `customMapping`) are stored under their canonical key.
 * - Every other non-empty source column is preserved in `customFields` by its header.
 * - A row is valid when it has a Name AND at least one of Phone / Email.
 */
export function parseRowMapped(
  raw: Record<string, string>,
  mapping: FieldMapping,
  customMapping?: CustomMapping,
): { parsed: ParsedLead; errors: string[] } {
  const errors: string[] = []
  const get = (f: InternalField): string => {
    const header = mapping[f]
    return header ? (raw[header]?.toString().trim() ?? '') : ''
  }

  const name = get('name')
  if (!name) errors.push('Name is required')

  const { e164, error: phoneErr } = normalizePhone(get('phone'))
  if (phoneErr) errors.push(phoneErr)

  const emailRaw = get('email').toLowerCase()
  if (emailRaw && !EMAIL_RE.test(emailRaw)) errors.push(`Invalid email "${emailRaw.slice(0, 40)}"`)
  const email = emailRaw && EMAIL_RE.test(emailRaw) ? emailRaw : null

  if (!e164 && !email) errors.push('Need a phone or an email')

  const { min: budgetMin, max: budgetMax } = parseBudget(get('budget'))

  const mappedHeaders = new Set(Object.values(mapping).filter(Boolean) as string[])
  const customFields: Record<string, string> = {}

  // 1) Niche custom fields → canonical keys (and mark their headers consumed)
  if (customMapping) {
    for (const [key, header] of Object.entries(customMapping)) {
      if (!header) continue
      mappedHeaders.add(header)
      const val = (raw[header] ?? '').toString().trim()
      if (val) customFields[key] = val
    }
  }

  // 2) Everything still unmapped → custom_fields by its original header (verbatim)
  for (const [k, v] of Object.entries(raw)) {
    if (mappedHeaders.has(k)) continue
    const val = (v ?? '').toString().trim()
    if (val && !(k in customFields)) customFields[k] = val
  }

  return {
    parsed: {
      name,
      phone:        e164,
      email,
      source:       get('source')       || null,
      city:         get('city')         || null,
      budgetMin,
      budgetMax,
      propertyType: get('propertyType') || null,
      timeline:     get('timeline')     || null,
      notes:        get('notes')        || null,
      customFields,
    },
    errors,
  }
}
