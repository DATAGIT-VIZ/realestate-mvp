import { NextRequest, NextResponse } from 'next/server'
import { getAdminClient } from '@/lib/supabase-admin'
import { requireAuth } from '@/lib/auth'
import { calcLeadScore } from '@/lib/twenty'
import { getMyWorkspaceId, getVisibleAgentIds } from '@/lib/workspace'
import { parseRowMapped, type FieldMapping, type CustomMapping } from '@/lib/lead-import'

type DedupStrategy = 'skip' | 'overwrite'

// ─── POST /api/crm/leads/import/commit ───────────────────────────────────────
// Body: { rows: raw rows, mapping: field→header, customMapping?, industry?, dedupStrategy }
export async function POST(req: NextRequest) {
  const { userId, response } = await requireAuth()
  if (response) return response

  const sb = getAdminClient()
  if (!sb) return NextResponse.json({ error: 'Database not configured' }, { status: 503 })

  const body = await req.json() as {
    rows: Record<string, string>[]
    mapping: FieldMapping
    customMapping?: CustomMapping
    industry?: string | null
    dedupStrategy: DedupStrategy
  }

  const { rows: rawRows, mapping = {}, customMapping = {}, industry = null, dedupStrategy = 'skip' } = body
  if (!Array.isArray(rawRows) || rawRows.length === 0) {
    return NextResponse.json({ error: 'No rows provided' }, { status: 400 })
  }

  const workspaceId = await getMyWorkspaceId(sb, userId)
  const agentIds    = await getVisibleAgentIds(sb, userId)

  // Create import batch record (best-effort)
  let batchId: string | null = null
  try {
    const { data: batch } = await sb
      .from('import_batches')
      .insert({ user_id: workspaceId ? userId : null, file_name: 'import', status: 'processing', total_rows: rawRows.length })
      .select('id')
      .single()
    batchId = batch?.id ?? null
  } catch {}

  // Parse + validate server-side (never trust the client)
  const parsed = rawRows.map((raw, i) => {
    const { parsed: p, errors } = parseRowMapped(raw, mapping, customMapping)
    return { rowIndex: i + 2, raw, parsed: p, errors }
  })

  const validRows = parsed.filter(r => r.errors.length === 0)

  // Fetch existing leads for dedup (by phone + email), scoped to visible agents
  const phones = validRows.map(r => r.parsed.phone).filter(Boolean) as string[]
  const emails = validRows.map(r => r.parsed.email).filter(Boolean) as string[]

  const phoneToId = new Map<string, string>()
  const emailToId = new Map<string, string>()
  if (phones.length > 0) {
    let q = sb.from('leads').select('id, phone').in('phone', phones)
    if (agentIds !== null) q = q.in('agent_id', agentIds)
    const { data } = await q
    for (const l of (data ?? [])) if (l.phone) phoneToId.set(l.phone as string, l.id as string)
  }
  if (emails.length > 0) {
    let q = sb.from('leads').select('id, email').in('email', emails)
    if (agentIds !== null) q = q.in('agent_id', agentIds)
    const { data } = await q
    for (const l of (data ?? [])) if (l.email) emailToId.set((l.email as string).toLowerCase(), l.id as string)
  }

  let inserted = 0, updated = 0, skipped = 0, errors = parsed.length - validRows.length

  const seenPhones = new Set<string>()
  const seenEmails = new Set<string>()
  const toInsert: typeof validRows = []
  const toUpdate: Array<{ id: string; row: typeof validRows[number] }> = []

  for (const r of validRows) {
    const phone = r.parsed.phone
    const email = r.parsed.email
    if (phone && seenPhones.has(phone)) { skipped++; continue }
    if (email && seenEmails.has(email)) { skipped++; continue }
    if (phone) seenPhones.add(phone)
    if (email) seenEmails.add(email)

    const existingId = (phone && phoneToId.get(phone)) || (email && emailToId.get(email)) || null
    if (existingId) {
      if (dedupStrategy === 'overwrite') toUpdate.push({ id: existingId, row: r })
      else skipped++
    } else {
      toInsert.push(r)
    }
  }

  const buildCustom = (p: typeof validRows[number]['parsed']): Record<string, string> => {
    const cf = { ...p.customFields }
    if (p.notes) cf['Notes'] = p.notes   // leads has no notes column — preserve as a custom field
    return cf
  }

  // Bulk insert new leads
  if (toInsert.length > 0) {
    const insertPayload = toInsert.map(r => {
      const p = r.parsed
      const score = calcLeadScore({
        phone:        p.phone   ?? '',
        email:        p.email   ?? '',
        budgetMin:    p.budgetMin  ?? undefined,
        budgetMax:    p.budgetMax  ?? undefined,
        timeline:     p.timeline   ?? '',
        sourcePortal: p.source     ?? '',
      })
      return {
        agent_id:      userId,
        workspace_id:  workspaceId,
        name:          p.name,
        phone:         p.phone,
        email:         p.email,
        city:          p.city,
        source:        p.source,
        budget_min:    p.budgetMin,
        budget_max:    p.budgetMax,
        property_type: p.propertyType,
        timeline:      p.timeline,
        status:        'New',
        intent_score:  score,
        industry,
        custom_fields: buildCustom(p),
        import_batch_id: batchId,
        failed_contact_attempts: 0,
      }
    })

    const CHUNK = 500
    for (let i = 0; i < insertPayload.length; i += CHUNK) {
      const chunk = insertPayload.slice(i, i + CHUNK)
      const { error: insErr } = await sb.from('leads').insert(chunk)
      if (insErr) { errors += chunk.length; console.error('[import/commit insert]', insErr.message) }
      else inserted += chunk.length
    }
  }

  // Update existing leads (overwrite strategy)
  for (const { id, row } of toUpdate) {
    const p = row.parsed
    const { error: upErr } = await sb.from('leads').update({
      name:          p.name,
      email:         p.email        ?? undefined,
      phone:         p.phone        ?? undefined,
      city:          p.city         ?? undefined,
      source:        p.source       ?? undefined,
      budget_min:    p.budgetMin    ?? undefined,
      budget_max:    p.budgetMax    ?? undefined,
      property_type: p.propertyType ?? undefined,
      timeline:      p.timeline     ?? undefined,
      ...(industry ? { industry } : {}),
      custom_fields: buildCustom(p),
    }).eq('id', id)
    if (upErr) errors++
    else updated++
  }

  if (batchId) {
    await sb.from('import_batches').update({
      status:   'done',
      inserted,
      skipped,
      failed:   errors,
      completed_at: new Date().toISOString(),
    }).eq('id', batchId)
  }

  return NextResponse.json({ inserted, updated, skipped, errors, batchId }, { status: 201 })
}
