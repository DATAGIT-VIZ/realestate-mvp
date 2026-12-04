import { NextRequest, NextResponse } from 'next/server'
import { getAdminClient } from '@/lib/supabase-admin'
import { requireAuth } from '@/lib/auth'
import { getVisibleAgentIds } from '@/lib/workspace'
import {
  TEMPLATE_HEADERS, parseRowMapped,
  type FieldMapping, type CustomMapping, type PreviewRow, type PreviewStats, type PreviewStatus,
} from '@/lib/lead-import'

export { TEMPLATE_HEADERS }
export type { PreviewRow, PreviewStats, PreviewStatus }

// ─── POST /api/crm/leads/import/preview ──────────────────────────────────────
// Body: { rows: raw rows (original headers), mapping: field→header }
export async function POST(req: NextRequest) {
  const { userId, response } = await requireAuth()
  if (response) return response

  const sb = getAdminClient()
  if (!sb) return NextResponse.json({ error: 'Database not configured' }, { status: 503 })

  const body = await req.json() as { rows: Record<string, string>[]; mapping: FieldMapping; customMapping?: CustomMapping }
  const rawRows = body.rows
  const mapping = body.mapping ?? {}
  const customMapping = body.customMapping ?? {}
  if (!Array.isArray(rawRows) || rawRows.length === 0) {
    return NextResponse.json({ error: 'No rows provided' }, { status: 400 })
  }

  // Parse + validate every row against the mapping
  const parsed = rawRows.map((raw, i) => {
    const { parsed: p, errors } = parseRowMapped(raw, mapping, customMapping)
    return { rowIndex: i + 2, raw, parsed: p, errors }
  })

  // Collect valid phones + emails for DB dedup query (scoped to visible agents)
  const agentIds = await getVisibleAgentIds(sb, userId)
  const validPhones = Array.from(new Set(
    parsed.filter(r => r.errors.length === 0 && r.parsed.phone).map(r => r.parsed.phone!)
  ))
  const validEmails = Array.from(new Set(
    parsed.filter(r => r.errors.length === 0 && r.parsed.email).map(r => r.parsed.email!)
  ))

  const phoneToId = new Map<string, string>()
  const emailToId = new Map<string, string>()

  if (validPhones.length > 0) {
    let q = sb.from('leads').select('id, phone').in('phone', validPhones)
    if (agentIds !== null) q = q.in('agent_id', agentIds)
    const { data } = await q
    for (const l of (data ?? [])) if (l.phone) phoneToId.set(l.phone as string, l.id as string)
  }
  if (validEmails.length > 0) {
    let q = sb.from('leads').select('id, email').in('email', validEmails)
    if (agentIds !== null) q = q.in('agent_id', agentIds)
    const { data } = await q
    for (const l of (data ?? [])) if (l.email) emailToId.set((l.email as string).toLowerCase(), l.id as string)
  }

  // Build preview rows with intra-file dedup
  const seenPhones = new Map<string, number>()
  const seenEmails = new Map<string, number>()
  const previewRows: PreviewRow[] = parsed.map(r => {
    if (r.errors.length > 0) {
      return { rowIndex: r.rowIndex, raw: r.raw, parsed: r.parsed, status: 'error' as PreviewStatus, errors: r.errors }
    }

    const phone = r.parsed.phone
    const email = r.parsed.email

    if (phone && seenPhones.has(phone)) {
      return { rowIndex: r.rowIndex, raw: r.raw, parsed: r.parsed, status: 'duplicate_phone', errors: [], duplicateReason: `Same phone as row ${seenPhones.get(phone)}` }
    }
    if (email && seenEmails.has(email)) {
      return { rowIndex: r.rowIndex, raw: r.raw, parsed: r.parsed, status: 'duplicate_name_email', errors: [], duplicateReason: `Same email as row ${seenEmails.get(email)}` }
    }
    if (phone) seenPhones.set(phone, r.rowIndex)
    if (email) seenEmails.set(email, r.rowIndex)

    if (phone && phoneToId.has(phone)) {
      return { rowIndex: r.rowIndex, raw: r.raw, parsed: r.parsed, status: 'duplicate_phone', errors: [], duplicateId: phoneToId.get(phone), duplicateReason: 'Phone already in database' }
    }
    if (email && emailToId.has(email)) {
      return { rowIndex: r.rowIndex, raw: r.raw, parsed: r.parsed, status: 'duplicate_name_email', errors: [], duplicateId: emailToId.get(email), duplicateReason: 'Email already in database' }
    }

    return { rowIndex: r.rowIndex, raw: r.raw, parsed: r.parsed, status: 'new', errors: [] }
  })

  const stats: PreviewStats = {
    total:      previewRows.length,
    new:        previewRows.filter(r => r.status === 'new').length,
    duplicates: previewRows.filter(r => r.status.startsWith('duplicate')).length,
    errors:     previewRows.filter(r => r.status === 'error').length,
  }

  return NextResponse.json({ rows: previewRows, stats })
}
