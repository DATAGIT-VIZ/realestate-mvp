import { NextRequest, NextResponse } from 'next/server'
import type { SupabaseClient } from '@supabase/supabase-js'
import { getAdminClient } from '@/lib/supabase-admin'
import { requireAuth } from '@/lib/auth'
import { DEV_AGENT } from '@/lib/workspace'

export const runtime = 'nodejs'

// Only the lead's own agent can see/change its tasks (dev bypass skips the check).
async function ownsLead(sb: SupabaseClient, leadId: string, userId: string): Promise<boolean> {
  if (userId === DEV_AGENT) return true
  const { data } = await sb.from('leads').select('id').eq('id', leadId).eq('agent_id', userId).maybeSingle()
  return !!data
}

export async function GET(
  _req: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  const { userId, response } = await requireAuth()
  if (response) return response

  const { id } = await params
  const sb = getAdminClient()
  if (!sb) return NextResponse.json({ error: 'DB not configured' }, { status: 503 })
  if (!(await ownsLead(sb, id, userId!))) return NextResponse.json({ error: 'Lead not found' }, { status: 404 })

  const { data, error } = await sb
    .from('lead_tasks')
    .select('*')
    .eq('lead_id', id)
    .order('due_date', { ascending: true })

  if (error) return NextResponse.json({ error: error.message }, { status: 400 })
  return NextResponse.json({ tasks: data ?? [] })
}

export async function POST(
  req: NextRequest,
  { params }: { params: Promise<{ id: string }> },
) {
  const { userId, response } = await requireAuth()
  if (response) return response

  const { id } = await params
  const sb = getAdminClient()
  if (!sb) return NextResponse.json({ error: 'DB not configured' }, { status: 503 })
  if (!(await ownsLead(sb, id, userId!))) return NextResponse.json({ error: 'Lead not found' }, { status: 404 })

  const body = await req.json()
  const { title, task_type, due_date, priority, notes, assigned_to } = body

  if (!title?.trim() || !due_date) {
    return NextResponse.json({ error: 'title and due_date are required' }, { status: 400 })
  }

  const { data, error } = await sb
    .from('lead_tasks')
    .insert({
      lead_id:     id,
      title:       title.trim(),
      task_type:   task_type   ?? 'Follow Up',
      due_date,
      priority:    priority    ?? 'Medium',
      notes:       notes       ?? null,
      assigned_to: assigned_to ?? null,
    })
    .select()
    .single()

  if (error) return NextResponse.json({ error: error.message }, { status: 400 })
  return NextResponse.json({ task: data }, { status: 201 })
}
