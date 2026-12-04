// Shared workspace-visibility helpers for multi-tenant data isolation.
//
// Model (see supabase migration 012):
//   • Every user owns exactly one workspace (owner_id = auth user id).
//   • A 'team' workspace (owner/admin) is the parent of its members' 'agent'
//     workspaces (parent_workspace_id = the team workspace id).
//   • Data rows (leads, activities, tasks, properties) are stamped with the
//     creator's workspace_id. Visibility = "is the row's workspace_id in the
//     set of workspaces this user can see?"
//
// All helpers take the SERVICE-ROLE admin client (RLS is bypassed, so scoping
// MUST be enforced here in query filters). They return `null` to mean
// "no scoping — see everything" for the dev-bypass user, preserving local
// DEV_BYPASS_AUTH behaviour.

import type { SupabaseClient } from '@supabase/supabase-js'

export const DEV_AGENT = '00000000-0000-0000-0000-000000000001'

export function isDevAgent(userId: string | null | undefined): boolean {
  return userId === DEV_AGENT
}

/** The current user's own workspace id (null if none / dev bypass). */
export async function getMyWorkspaceId(
  sb: SupabaseClient,
  userId: string | null,
): Promise<string | null> {
  if (!userId || userId === DEV_AGENT) return null
  const { data } = await sb
    .from('workspaces')
    .select('id')
    .eq('owner_id', userId)
    .limit(1)
    .maybeSingle()
  return (data?.id as string) ?? null
}

/**
 * All workspace ids visible to this user:
 *   • team owner/admin → own workspace + every child agent workspace
 *   • agent / solo     → just their own workspace
 * Returns null for the dev-bypass user (meaning: do not scope).
 */
export async function getVisibleWorkspaceIds(
  sb: SupabaseClient,
  userId: string | null,
): Promise<string[] | null> {
  if (!userId || userId === DEV_AGENT) return null

  const { data: mine } = await sb
    .from('workspaces')
    .select('id, plan')
    .eq('owner_id', userId)
    .limit(1)
    .maybeSingle()

  if (!mine) return []
  const ids = [mine.id as string]

  if (mine.plan === 'team') {
    const { data: children } = await sb
      .from('workspaces')
      .select('id')
      .eq('parent_workspace_id', mine.id)
    for (const c of children ?? []) ids.push(c.id as string)
  }

  return ids
}

/**
 * The auth user ids (workspace owners) visible to this user — for routes that
 * still filter rows by agent_id rather than workspace_id. Null in dev bypass.
 */
export async function getVisibleAgentIds(
  sb: SupabaseClient,
  userId: string | null,
): Promise<string[] | null> {
  if (!userId || userId === DEV_AGENT) return null

  const visibleWorkspaces = await getVisibleWorkspaceIds(sb, userId)
  if (visibleWorkspaces === null) return null
  if (visibleWorkspaces.length === 0) return [userId]

  const { data } = await sb
    .from('workspaces')
    .select('owner_id')
    .in('id', visibleWorkspaces)

  const owners = (data ?? []).map(w => w.owner_id as string).filter(Boolean)
  // Always include self even if the workspace row is missing.
  return Array.from(new Set([userId, ...owners]))
}

/**
 * Apply owner-sees-team scoping to a `leads` query builder:
 *   • visibleWs === null → dev bypass, no scoping
 *   • []                 → only the user's own (by agent_id)
 *   • [ids]              → workspace_id in set, OR legacy null-workspace rows the
 *                          user owns by agent_id
 * Works for select / update / delete builders.
 */
export function applyLeadScope<
  T extends { eq(col: string, val: unknown): T; or(filter: string): T },
>(q: T, userId: string | null, visibleWs: string[] | null): T {
  if (visibleWs === null) return q
  if (visibleWs.length === 0) return q.eq('agent_id', userId!)
  return q.or(`workspace_id.in.(${visibleWs.join(',')}),and(workspace_id.is.null,agent_id.eq.${userId})`)
}
