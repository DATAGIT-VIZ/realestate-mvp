import { NextRequest, NextResponse } from 'next/server'
import { randomBytes } from 'node:crypto'
import type { SupabaseClient } from '@supabase/supabase-js'
import { requireAuth } from '@/lib/auth'
import { getAdminClient } from '@/lib/supabase-admin'
import { DEV_AGENT } from '@/lib/workspace'

export const runtime = 'nodejs'

const sleep = (ms: number) => new Promise(r => setTimeout(r, ms))

// The trigger (handle_new_user) creates the profile + solo workspace a moment
// after the auth user is inserted. Poll briefly for the new user's workspace.
async function waitForWorkspace(sb: SupabaseClient, ownerId: string): Promise<string | null> {
  for (let i = 0; i < 6; i++) {
    const { data } = await sb.from('workspaces').select('id').eq('owner_id', ownerId).maybeSingle()
    if (data?.id) return data.id as string
    await sleep(250)
  }
  return null
}

function genPassword(): string {
  // 16-char url-safe token — strong, easy to copy once.
  return randomBytes(12).toString('base64url').slice(0, 16)
}

// POST /api/team/members/create
// Body: { email, full_name, role: 'manager' | 'agent' }
// Creates a confirmed auth login (no email required) and attaches it as an
// agent sub-workspace under the caller's team workspace.
export async function POST(req: NextRequest) {
  const { userId, response } = await requireAuth()
  if (response) return response

  const sb = getAdminClient()
  if (!sb) return NextResponse.json({ error: 'Database not configured' }, { status: 503 })

  const body = await req.json().catch(() => ({}))
  const email = String(body.email ?? '').trim().toLowerCase()
  const fullName = String(body.full_name ?? '').trim()
  const role = body.role === 'manager' ? 'manager' : 'agent'

  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    return NextResponse.json({ error: 'A valid email is required' }, { status: 400 })
  }

  const isDev = userId === DEV_AGENT

  // ── Resolve the caller's workspace + authorize as admin ──────────────────────
  let ownerWorkspaceId: string | null = null
  if (!isDev) {
    const { data: myWs } = await sb
      .from('workspaces')
      .select('id, plan')
      .eq('owner_id', userId!)
      .maybeSingle()

    if (!myWs?.id) {
      return NextResponse.json({ error: 'Your workspace was not found. Sign out and back in, then retry.' }, { status: 400 })
    }

    const { data: myProfile } = await sb.from('profiles').select('role').eq('id', userId!).maybeSingle()
    const isAdmin = myProfile?.role === 'admin' || myWs.plan === 'team'

    if (!isAdmin) {
      // First-time owner on a solo workspace → auto-promote to team admin so they
      // can add members (mirrors promote_to_team()).
      await sb.from('workspaces').update({ plan: 'team', updated_at: new Date().toISOString() }).eq('id', myWs.id)
      await sb.from('profiles').update({ role: 'admin' }).eq('id', userId!)
    } else if (myWs.plan !== 'team') {
      await sb.from('workspaces').update({ plan: 'team', updated_at: new Date().toISOString() }).eq('id', myWs.id)
    }

    ownerWorkspaceId = myWs.id as string
  }

  // ── Create the confirmed auth user ───────────────────────────────────────────
  const tempPassword = genPassword()
  const { data: created, error: createErr } = await sb.auth.admin.createUser({
    email,
    password: tempPassword,
    email_confirm: true,
    user_metadata: { full_name: fullName || email.split('@')[0] },
  })

  if (createErr || !created?.user) {
    const msg = createErr?.message ?? 'Could not create the account'
    const dup = /already|exists|registered/i.test(msg)
    return NextResponse.json({ error: dup ? 'A user with this email already exists.' : msg }, { status: dup ? 409 : 500 })
  }

  const newUserId = created.user.id

  // ── Attach as an agent sub-workspace under the owner + set role ──────────────
  if (!isDev && ownerWorkspaceId) {
    const childWsId = await waitForWorkspace(sb, newUserId)
    if (childWsId) {
      await sb.from('workspaces').update({
        plan: 'agent',
        parent_workspace_id: ownerWorkspaceId,
        updated_at: new Date().toISOString(),
      }).eq('id', childWsId)
    } else {
      // Trigger hasn't landed — create the workspace row ourselves (owner_id is unique).
      await sb.from('workspaces').upsert(
        { owner_id: newUserId, name: fullName || email.split('@')[0], plan: 'agent', parent_workspace_id: ownerWorkspaceId },
        { onConflict: 'owner_id' },
      )
    }
  }

  // Ensure the profile row exists with the chosen role (upsert covers trigger race).
  await sb.from('profiles').upsert(
    { id: newUserId, email, full_name: fullName || email.split('@')[0], role },
    { onConflict: 'id' },
  )

  return NextResponse.json({ email, tempPassword, role, userId: newUserId }, { status: 201 })
}
