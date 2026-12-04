import { NextResponse } from 'next/server'
import { requireAuth } from '@/lib/auth'
import { getAdminClient } from '@/lib/supabase-admin'
import { DEV_AGENT } from '@/lib/workspace'

export const runtime = 'nodejs'

// GET /api/team/members — real member logins under the caller's team workspace.
// (Distinct from /api/team, which lists the legacy name-only `team_members` roster.)
export async function GET() {
  const { userId, response } = await requireAuth()
  if (response) return response

  const sb = getAdminClient()
  if (!sb) return NextResponse.json({ error: 'Database not configured' }, { status: 503 })

  // Resolve the set of child agent workspaces to list.
  let childWorkspaces: { id: string; owner_id: string }[] = []

  if (userId === DEV_AGENT) {
    const { data } = await sb.from('workspaces').select('id, owner_id').eq('plan', 'agent')
    childWorkspaces = (data ?? []) as { id: string; owner_id: string }[]
  } else {
    const { data: myWs } = await sb.from('workspaces').select('id').eq('owner_id', userId!).maybeSingle()
    if (!myWs?.id) return NextResponse.json({ members: [] })
    const { data } = await sb.from('workspaces').select('id, owner_id').eq('parent_workspace_id', myWs.id)
    childWorkspaces = (data ?? []) as { id: string; owner_id: string }[]
  }

  if (childWorkspaces.length === 0) return NextResponse.json({ members: [] })

  const ownerIds = childWorkspaces.map(w => w.owner_id).filter(Boolean)
  const { data: profiles } = await sb
    .from('profiles')
    .select('id, email, full_name, role, created_at')
    .in('id', ownerIds)

  const wsByOwner = new Map(childWorkspaces.map(w => [w.owner_id, w.id]))
  const members = (profiles ?? []).map(p => ({
    user_id: p.id,
    workspace_id: wsByOwner.get(p.id) ?? null,
    email: p.email,
    full_name: p.full_name,
    role: p.role,
    created_at: p.created_at,
  }))

  return NextResponse.json({ members })
}
