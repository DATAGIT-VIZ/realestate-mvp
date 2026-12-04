// Niche-adaptive field schema.
//
// Selecting an Industry/niche reshapes which fields appear across the import
// column-mapper, the Add/Edit Lead form, and the lead detail page — WITHOUT any
// new DB columns. A field is either:
//   • storage:'core'   → maps to a real `leads` column (coreColumn)
//   • storage:'custom' → stored under leads.custom_fields[key] (JSONB)
//
// The follow-up / call cadence is deliberately NOT modelled as fields — it lives
// in the activity timeline + Gap Engine, which is what surfaces cold leads.
//
// Safe to import in both client components and server routes (no server-only deps).

// Core columns an import field can target (these match lead-import's InternalField).
export type CoreColumn =
  | 'name' | 'phone' | 'email' | 'source' | 'city' | 'budget' | 'propertyType' | 'timeline' | 'notes' | 'dealValue'

export type FieldType =
  | 'text' | 'email' | 'phone' | 'url' | 'number' | 'date' | 'select' | 'textarea'

export interface FieldDef {
  /** canonical key — for custom fields this is the custom_fields JSON key; for core it mirrors coreColumn */
  key: string
  label: string
  type: FieldType
  required?: boolean
  storage: 'core' | 'custom'
  coreColumn?: CoreColumn
  options?: string[]
  /** lowercase header hints used to auto-map imported columns */
  aliases?: string[]
}

export const NICHES = ['Real Estate', 'Hospitality', 'D2C', 'Other'] as const
export type Niche = typeof NICHES[number]

// ─── Shared core field builders ────────────────────────────────────────────────
const F = {
  name: (label = 'Name', aliases: string[] = []): FieldDef => ({
    key: 'name', label, type: 'text', required: true, storage: 'core', coreColumn: 'name',
    aliases: ['name', 'full name', 'full_name', 'contact name', 'lead name', 'lead_name', 'customer', 'customer name', ...aliases],
  }),
  phone: (label = 'Phone'): FieldDef => ({
    key: 'phone', label, type: 'phone', storage: 'core', coreColumn: 'phone',
    aliases: ['phone', 'phone number', 'phone_number', 'mobile', 'mobile no', 'mobile number', 'contact', 'contact no', 'contact number', 'whatsapp', 'cell', 'ph no'],
  }),
  email: (label = 'Email'): FieldDef => ({
    key: 'email', label, type: 'email', storage: 'core', coreColumn: 'email',
    aliases: ['email', 'emails', 'email address', 'email id', 'e-mail', 'email_id', 'mail'],
  }),
  source: (label = 'Lead Source', aliases: string[] = []): FieldDef => ({
    key: 'source', label, type: 'text', storage: 'core', coreColumn: 'source',
    aliases: ['lead source', 'source', 'channel', 'portal', 'platform', 'utm_source', 'medium', ...aliases],
  }),
  city: (label = 'Location / City'): FieldDef => ({
    key: 'city', label, type: 'text', storage: 'core', coreColumn: 'city',
    aliases: ['city', 'location', 'area', 'locality', 'region'],
  }),
  budget: (label = 'Budget / Value'): FieldDef => ({
    key: 'budget', label, type: 'text', storage: 'core', coreColumn: 'budget',
    aliases: ['budget', 'budget range', 'price', 'price range', 'amount', 'deal value', 'order value', 'cart value', 'value'],
  }),
  propertyType: (label = 'Type / Category'): FieldDef => ({
    key: 'propertyType', label, type: 'text', storage: 'core', coreColumn: 'propertyType',
    aliases: ['property type', 'unit type', 'type', 'category', 'configuration', 'bhk', 'requirement', 'product'],
  }),
  timeline: (label = 'Timeline'): FieldDef => ({
    key: 'timeline', label, type: 'text', storage: 'core', coreColumn: 'timeline',
    aliases: ['timeline', 'time frame', 'when to buy', 'purchase timeline'],
  }),
  notes: (label = 'Notes', aliases: string[] = []): FieldDef => ({
    key: 'notes', label, type: 'textarea', storage: 'core', coreColumn: 'notes',
    aliases: ['notes', 'remarks', 'comments', 'note', 'remark', 'description', 'message', ...aliases],
  }),
  dealValue: (label = 'Deal / Contract value (₹)'): FieldDef => ({
    key: 'deal_value', label, type: 'number', storage: 'core', coreColumn: 'dealValue',
    aliases: ['deal value', 'contract value', 'value', 'deal size', 'contract', 'estimated value', 'quote'],
  }),
}

// ─── Per-niche field sets ───────────────────────────────────────────────────────
const REAL_ESTATE: FieldDef[] = [
  F.name('Client Name'),
  F.phone(),
  F.email(),
  F.source(),
  F.city(),
  F.budget('Budget'),
  F.propertyType(),
  F.timeline(),
  F.dealValue('Budget / Deal value (₹)'),
  F.notes(),
]

const HOSPITALITY: FieldDef[] = [
  F.name('Restaurant / Brand', ['restaurant', 'brand', 'hospitality brand', 'restaurant/hospitality brand', 'outlet', 'property name', 'establishment']),
  { key: 'contact_person', label: 'Contact Person', type: 'text', storage: 'custom',
    aliases: ['contact person', 'contact name', 'poc', 'owner', 'manager', 'decision maker'] },
  F.phone(),
  F.email(),
  { key: 'website', label: 'Website', type: 'url', storage: 'custom',
    aliases: ['website', 'url', 'site', 'web', 'web address'] },
  { key: 'booking_system_pms', label: 'Booking System / PMS', type: 'text', storage: 'custom',
    aliases: ['booking system', 'pms', 'booking system/pms', 'booking', 'property management system'] },
  F.source('Lead Source'),
  F.dealValue(),
  { key: 'next_steps', label: 'Next Steps', type: 'textarea', storage: 'custom',
    aliases: ['next steps', 'next step', 'action', 'next action'] },
  F.notes('Notes / Reference', ['extra notes', 'reference', 'extra notes/reference']),
]

// D2C — minimal stub for now; will be expanded with D2C-specific fields later.
const D2C: FieldDef[] = [
  F.name('Customer / Brand'),
  F.phone(),
  F.email(),
  F.source('Channel', ['utm_source', 'ad channel', 'store']),
  F.dealValue(),
  F.notes(),
]

const OTHER: FieldDef[] = [
  F.name('Name'),
  F.phone(),
  F.email(),
  F.source(),
  F.notes(),
]

const SCHEMA: Record<Niche, FieldDef[]> = {
  'Real Estate': REAL_ESTATE,
  'Hospitality': HOSPITALITY,
  'D2C': D2C,
  'Other': OTHER,
}

/** Fields for a niche. Unknown/free-text niches fall back to the generic "Other" set. */
export function getNicheFields(industry?: string | null): FieldDef[] {
  if (industry && industry in SCHEMA) return SCHEMA[industry as Niche]
  return OTHER
}

/** A lead is valid with a Name AND at least one of Phone / Email. */
export function isLeadValid(name: string, phone: string, email: string): boolean {
  return !!name.trim() && (!!phone.trim() || !!email.trim())
}

/** Human label for a custom_fields key, using the niche schema when known
 *  (falls back to the raw key, which for imports is already the original header). */
export function customFieldLabel(industry: string | null | undefined, key: string): string {
  const def = getNicheFields(industry).find(f => f.storage === 'custom' && f.key === key)
  return def?.label ?? key
}

// ─── Per-niche stage labels/descriptions ────────────────────────────────────────
// The stored `status` stays canonical (New/Cold/Warm/Hot/Closed/Hold/Disqualified);
// only how it READS changes per niche's sales motion. Engine/rules untouched.
export interface StageDef { label: string; description: string }

export const CANONICAL_STATUSES = ['New', 'Cold', 'Warm', 'Hot', 'Closed', 'Hold', 'Disqualified'] as const

const RE_STAGES: Record<string, StageDef> = {
  New:          { label: 'New',          description: 'Fresh lead — no contact attempts yet' },
  Cold:         { label: 'Cold',         description: 'Contacted — requirements not yet confirmed' },
  Warm:         { label: 'Warm',         description: 'VM / OBM / site visit done' },
  Hot:          { label: 'Hot',          description: 'EOI received — near booking' },
  Closed:       { label: 'Closed',       description: 'Deal done — booking / registration' },
  Hold:         { label: 'Hold',         description: 'Paused — resumes on the hold date' },
  Disqualified: { label: 'Disqualified', description: 'Dropped — no fit or no contact' },
}

// Aixture sales motion: audit → report → call → proposal → won
const HOSPITALITY_STAGES: Record<string, StageDef> = {
  New:          { label: 'New prospect',  description: 'New boutique-stay prospect — not contacted yet' },
  Cold:         { label: 'Contacted',     description: 'Reached out — audit not done yet' },
  Warm:         { label: 'Audit / report',description: 'Booking-flow audit done or report sent' },
  Hot:          { label: 'Call / proposal',description: 'On a call or proposal out — near close' },
  Closed:       { label: 'Won — client',  description: 'Signed — now an Aixture client' },
  Hold:         { label: 'Hold',          description: 'Paused — resumes on the hold date' },
  Disqualified: { label: 'Disqualified',  description: 'Not a fit / unresponsive' },
}

// Lexsis sales motion: interest → demo → proposal → won
const D2C_STAGES: Record<string, StageDef> = {
  New:          { label: 'New prospect',  description: 'New D2C/Shopify brand — not contacted yet' },
  Cold:         { label: 'Contacted',     description: 'Reached out — no demo yet' },
  Warm:         { label: 'Audit / demo',  description: 'Traffic audit or Lexsis demo done' },
  Hot:          { label: 'Proposal sent', description: 'Proposal out — near close' },
  Closed:       { label: 'Won — client',  description: 'Signed — now a Lexsis client' },
  Hold:         { label: 'Hold',          description: 'Paused — resumes on the hold date' },
  Disqualified: { label: 'Disqualified',  description: 'Not a fit / unresponsive' },
}

const STAGES: Record<Niche, Record<string, StageDef>> = {
  'Real Estate': RE_STAGES,
  'Hospitality': HOSPITALITY_STAGES,
  'D2C':         D2C_STAGES,
  'Other':       RE_STAGES,
}

/** Stage label/description map for a niche (falls back to the real-estate/generic set). */
export function getNicheStages(industry?: string | null): Record<string, StageDef> {
  if (industry && industry in STAGES) return STAGES[industry as Niche]
  return RE_STAGES
}

/** One canonical status's label+description for a niche. Unknown status → passthrough label. */
export function getStage(industry: string | null | undefined, status: string): StageDef {
  return getNicheStages(industry)[status] ?? { label: status, description: '' }
}

// ─── Money metric + weighted pipeline ────────────────────────────────────────────
/** Single money accessor: service deal_value first, legacy RE budget as fallback. */
export function leadMoney(l: { dealValue?: number | null; budgetMax?: number | null; budgetMin?: number | null }): number {
  return l.dealValue ?? l.budgetMax ?? l.budgetMin ?? 0
}

/** Win-probability by canonical stage — for weighted pipeline forecasting. */
export const STAGE_PROBABILITY: Record<string, number> = {
  New: 0.1, Cold: 0.25, Warm: 0.5, Hot: 0.75, Closed: 1, Hold: 0.1, Disqualified: 0,
}

/** Weighted (probability-adjusted) value of a lead. */
export function weightedMoney(l: { status?: string | null; dealValue?: number | null; budgetMax?: number | null; budgetMin?: number | null }): number {
  return leadMoney(l) * (STAGE_PROBABILITY[l.status ?? 'New'] ?? 0)
}
