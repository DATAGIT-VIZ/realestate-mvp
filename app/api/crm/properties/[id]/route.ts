import { NextRequest, NextResponse } from 'next/server'
import { requireAuth } from '@/lib/auth'
import { getAdminClient } from '@/lib/supabase-admin'
import { getVisibleWorkspaceIds } from '@/lib/workspace'

// Apply workspace scoping (own + team catalog; legacy null rows editable by all).
// Returns the query unchanged in dev bypass.
function scopeToWorkspace<T extends { or: (f: string) => T }>(q: T, visibleWs: string[] | null): T {
  if (visibleWs !== null && visibleWs.length > 0) {
    return q.or(`workspace_id.in.(${visibleWs.join(',')}),workspace_id.is.null`)
  }
  return q
}

export async function PATCH(req: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const { userId, response } = await requireAuth()
  if (response) return response

  const sb = getAdminClient()
  if (!sb) return NextResponse.json({ data: null, error: 'Supabase not configured' }, { status: 503 })

  const { id } = await params
  const body   = await req.json()
  // Never let the client move a property between workspaces.
  const { workspace_id: _ignore, ...patch } = body

  const visibleWs = await getVisibleWorkspaceIds(sb, userId)
  let q = sb.from('properties')
    .update({ ...patch, updated_at: new Date().toISOString() })
    .eq('id', id)
  q = scopeToWorkspace(q, visibleWs)

  const { data, error } = await q.select().single()

  if (error) return NextResponse.json({ data: null, error: error.message }, { status: 400 })
  return NextResponse.json({ data: { property: data }, error: null })
}

export async function DELETE(_req: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const { userId, response } = await requireAuth()
  if (response) return response

  const sb = getAdminClient()
  if (!sb) return NextResponse.json({ data: null, error: 'Supabase not configured' }, { status: 503 })

  const { id } = await params

  const visibleWs = await getVisibleWorkspaceIds(sb, userId)
  let q = sb.from('properties').delete().eq('id', id)
  q = scopeToWorkspace(q, visibleWs)

  const { error } = await q
  if (error) return NextResponse.json({ data: null, error: error.message }, { status: 400 })
  return NextResponse.json({ data: { deleted: true }, error: null })
}
