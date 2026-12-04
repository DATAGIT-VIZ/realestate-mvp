# Lead Lifecycle Walkthrough & Niche-Coherence Audit

**Branch:** `personal` (multi-niche fork). **Focus niches:** Hospitality, D2C (Real Estate behavior must stay intact).
**Live state:** ~225 hospitality leads imported.
**Scope:** End-to-end journey of a NEW hospitality lead through every stage, plus a per-surface audit for niche-coherence and data-sync.
**Status:** Read-only analysis. No code changed.

---

## 0. TL;DR — The Three Structural Facts

1. **The Gap Engine does not exist in the database.** `GAP_ENGINE_SPEC.md` §10 requires `gap_days`, `rescue_priority`, `decay_flagged`, `last_contact_at`, `follow_up_date`, `hold_until`, `hold_reason`, `hold_previous_status` on `leads`. **None of these columns exist** (`supabase-full-setup.sql:103–162`, confirmed absent). There is **no nightly cron** computing them (`vercel.json` only has `reminders` + `sequences`). The Today view fakes the whole engine client-side from `leads.updated_at`.

2. **Several lifecycle writes silently no-op**, because the activity handler writes to columns that don't exist: `follow_up_date`, `hold_until`, `hold_previous_status` (`app/api/crm/leads/[id]/activities/route.ts:208–218`). And **Hold crashes** — `resolveLeadState` returns `status:'Hold'`, but the `leads_status_check` constraint (`supabase-full-setup.sql:168`) forbids `'Hold'`, so the UPDATE throws.

3. **Every rep-facing surface is real-estate-locked copy** (property/budget/site-visit/BHK/EOI/rupees) and the AI Advisor's system prompt literally says *"a CRM for real estate agents, brokers and developers in India"* with zero `industry` awareness. The lifecycle **engine** is niche-neutral; the **presentation and AI layers are not**.

Plus a scoping inconsistency: lead counts are computed three different ways across surfaces, so numbers disagree between Dashboard, Leads list, Today, Broadcast, and Advisor.

---

## 1. Stage-by-Stage Journey of a New Hospitality Lead

Legend for wiring: **✅ wired** · **🟡 partial** · **🎭 simulated/client-side** · **❌ missing/broken**

### Stage: CAPTURE / IMPORT

| What the user does | What the system *should* do | What it *actually* does | Wiring |
|---|---|---|---|
| Uploads a CSV of 225 hospitality leads; maps columns; picks Industry = Hospitality | Parse rows, map core + niche custom fields, stamp `industry`+`workspace_id`, set `status=New`, **seed activity timeline from historical follow-up columns**, compute initial gap/last_contact | Parses + dedups (`lib/lead-import.ts:106`), inserts with `status:'New'`, `industry`, `custom_fields`, `intent_score`, `workspace_id`, `failed_contact_attempts:0` (`app/api/crm/leads/import/commit/route.ts:104–143`). Historical follow-up data is dumped verbatim into `custom_fields` as dead text. **No activity rows created. No gap/last_contact set.** | 🟡 |
| Adds a single lead via the form | Same, single-row | `POST /api/crm/leads` creates lead, auto CS ID via trigger, dedup by phone+email. No activities. | ✅ (create) / ❌ (no timeline) |

**Backfill gap (the big one):** imported hospitality sheets carry *First Call Date/Notes, 2nd/3rd Follow-up Date/Notes, Meeting Scheduled At, Next Step, Status, Attempted*. All of it lands in `custom_fields` as display-only strings (`lib/lead-import.ts:144–149`). Because **no `lead_activities` rows are created**, the lifecycle engine, gap engine, and Today view treat all 225 leads as brand-new with zero history. A lead that was called 3 times and went silent 40 days ago looks identical to one that arrived 5 minutes ago. See §4 for the backfill mapping.

### Stage: NEW

| Aspect | Should | Actual | Wiring |
|---|---|---|---|
| Status | `New` until first contact | `New` on insert (`import/commit:127`) | ✅ |
| Today view | Appears in **Fresh** lane, newest first, cap 8 (spec) / cap 10 (code) | Appears in **"New leads"** lane (`app/dashboard/today/page.tsx:217–219`, `NEW_CAP=10`). Reason line & facts are real-estate copy (budget/propertyType/locality — `today/page.tsx:650–655`) → shows blanks for hospitality | 🎭 client-side |
| Dashboard/Insights | Count toward pipeline/funnel | Dashboard is **100% hardcoded demo data** — does not read this lead at all (`app/dashboard/page.tsx` — DEMO_EVENTS, RETENTION_DATA, `Math.random()` pipeline) | 🎭 |
| Intent score | Seeded from phone/email/budget/timeline/source | `recalcLeadScore` / `calcLeadScore` runs, but weights are real-estate (magicbricks/99acres, budget bands, BHK) — hospitality leads score low/noise (`lib/leadScore.ts:62–89`) | 🟡 niche-skewed |

### Stage: COLD (first contact attempted)

| Aspect | Should | Actual | Wiring |
|---|---|---|---|
| Trigger | Call Made (non-"No Response"), Call Missed, WhatsApp Sent/Received, Email Sent/Received → New→Cold | `resolveLeadState` applies exactly this (`lib/resolveLeadState.ts:17–33, 169–191`) | ✅ |
| Activity logged | Row in `lead_activities` with agent_id, workspace_id | Inserted (`activities/route.ts:174–199`) | ✅ |
| NC counter | `Call Made/Missed` + `No Response` increments `failed_contact_attempts`; 5 → Disqualified; positive call or inbound WA resets | Implemented (`resolveLeadState.ts:138–163`), persisted (`activities/route.ts:209`) | ✅ |
| `last_contact_at` / gap recompute | Update `last_contact_at`, recompute `gap_days`/`rescue_priority` in-request (GAP_ENGINE §2/§3) | **Not done.** Handler never touches these (they don't exist). Today derives "quiet" from `updated_at` instead (`today/page.tsx:224`) | ❌ |

### Stage: WARM (requirements confirmed)

| Aspect | Should | Actual | Wiring |
|---|---|---|---|
| Trigger | VM Done / OBM Done / Site Visit Done → Cold→Warm (min) | Implemented (`resolveLeadState.ts:22–24`); milestone idempotency enforced (`:85`) | ✅ engine |
| Niche fit | For hospitality these milestones should be *Demo/Tasting/Property Walkthrough done* | Activity types are hard-coded real-estate nouns ("VM Done", "OBM Done", "Site Visit Done") across the UI, advisor, tasks, and lead detail (`app/dashboard/leads/[id]/page.tsx:262–273`) | ❌ niche |
| Today reason line | Stage-appropriate nudge | Hard-coded "Warm, but quiet… **Book the site visit.**" (`today/page.tsx:139`) | ❌ niche |

### Stage: HOT (serious intent / EOI)

| Aspect | Should | Actual | Wiring |
|---|---|---|---|
| Trigger | EOI Received → Warm→Hot (min) | Implemented (`resolveLeadState.ts:25`) | ✅ engine |
| Niche fit | Hospitality = *contract/proposal accepted*; "EOI" is real-estate | Labelled "EOI Received" everywhere | ❌ niche |
| Hot decay | Nightly sets `decay_flagged` when Hot + gap ≥ 7d; Today highlights (GAP §9, LIFECYCLE §9.4) | `decay_flagged` column & job **do not exist**; Today approximates with `QUIET_AFTER.Hot = 1` day idle (`today/page.tsx:37`) | ❌ |
| Today reason | "Hot lead — N days since contact" | Hard-coded "Hot lead… **Push for the booking.**" (`today/page.tsx:138`) | ❌ niche |

### Stage: CLOSED (terminal)

| Aspect | Should | Actual | Wiring |
|---|---|---|---|
| Trigger | Deal Closed → Closed; terminal blocks further activity except Note/Status Changed | Implemented (`resolveLeadState.ts:27, 92`) | ✅ |
| Niche fit | Hospitality = *contract signed / went live*; "Deal Closed" is generic enough | OK-ish | 🟡 |

### Stage: HOLD (rep pause)

| Aspect | Should | Actual | Wiring |
|---|---|---|---|
| Trigger | Rep sets Hold with `hold_until`+reason (≤90d); stores `hold_previous_status`; nightly auto-restores | Engine validates and returns `status:'Hold'`, `hold_previous_status` (`resolveLeadState.ts:106–129`) | ✅ engine |
| Persistence | Write `status='Hold'`, `hold_until`, `hold_previous_status` to `leads` | **BROKEN TWICE:** (1) `leads_status_check` forbids `'Hold'` (`supabase-full-setup.sql:168`) → the status UPDATE **throws**; (2) even if it didn't, `hold_until`/`hold_previous_status` columns don't exist so they no-op (`activities/route.ts:210–211`). Hold is effectively non-functional and errors. No auto-restore job. | ❌ |

### Stage: DISQUALIFIED (terminal)

| Aspect | Should | Actual | Wiring |
|---|---|---|---|
| Trigger | NC ≥ 5 → auto-Disqualified with audit note; or owner override + reason | Implemented (`resolveLeadState.ts:143–154, 97–103`) | ✅ |
| Audit | Log Status Changed row on auto-transition | `auditNote` is stored *inside the activity's* `activity_data.auditNote` (`activities/route.ts:189`) rather than as a separate `Status Changed` row (LIFECYCLE §8.5 wants a distinct row) | 🟡 |

### Cross-cutting lifecycle gaps

- **Follow Up Set → Due Today is broken end-to-end.** Handler sets `leadUpdate.follow_up_date` (`activities/route.ts:216–218`) but the column doesn't exist, so it no-ops. A 9 AM notification *is* scheduled (`:228–240`), but the Today "Follow-ups due" lane reads from the separate `lead_tasks` table (`today/page.tsx:184, 207–215`), **not** from `follow_up_date`. So the reminder fires while the follow-up never appears in Due Today unless a `lead_tasks` row was also created. The Today page's own `saveLog` path *does* create a `lead_tasks` row on "callback" (`today/page.tsx:399–405`), which papers over this for calls logged *from Today* only.
- **`Site Visit Scheduled` / `Follow Up Set`** are accepted by the route's `ActivityType` union but `Follow Up Set` is **not** handled by `resolveLeadState` (no case) — it falls through to the NC/advance block harmlessly, but the spec's "no transition + set follow_up_date" is only half-wired.
- **No gap recompute anywhere.** `recalcLeadScore` only updates `intent_score`. `gap_days`/`rescue_priority`/`decay_flagged`/`last_contact_at` are never written by any path (import, activity, or cron).

---

## 2. Per-Surface Audit

### Dashboard — `app/dashboard/page.tsx`
- **Data/scoping:** ❌ Reads **no live data**. Calendar events (`"Site visit — Priya Sharma"`, `"Sobha Neopolis"`, `"Builder review — DLF"` ~lines 311–316), retention chart (`RETENTION_DATA`), and pipeline (`15_000_000 + Math.random()*40_000_000` ~line 216) are all hardcoded demo. A real workspace with 225 hospitality leads sees **none of them**.
- **Niche:** ❌ Budget in ₹ Cr/L; column header `PROJECT` (~line 700); "Portals drive most leads, but referrals convert 2× better" (~line 519).
- **Verdict:** This is the single largest data-sync hole — the home screen is a mock.

### Insights — `app/api/insights/route.ts` (+ insights page)
- **Data/scoping:** 🟡 Reads live leads scoped via `getVisibleAgentIds` (~line 147). **But** if fewer than `DEMO_THRESHOLD = 5` real activities exist, it injects fabricated demo activities (`buildDemoActivities`, ~lines 200–203) and returns `demo:true`.
- **Niche:** ❌ Demo activities are pure real-estate: `"loved the 3 BHK unit"`, `"EOI amount paid, booking form being processed"`, `"AgreementToSale"` (~lines 65–70). For the current workspace (225 leads, likely few logged activities) this means **Insights will show fake BHK/EOI data to a hospitality user.**

### Today — `app/dashboard/today/page.tsx`
- **Data/scoping:** 🎭 Fetches `/api/crm/leads?limit=200` (workspace-scoped), `/api/crm/tasks`, `/api/crm/activities`. Implements the 3 lanes (Follow-ups/New/Going-quiet ≈ Due/Fresh/Slipping) but computes `rescue`, `rank`, and "quiet" **entirely client-side from `updated_at`** (`:91–115, 224`) — the spec's stored `gap_days`/`rescue_priority` are ignored because they don't exist. `limit=200` silently caps the universe (fine at 225 today, wrong soon).
- **Niche:** ❌ "Book the site visit"/"Push for the booking" (`:138–139`); facts row shows budget/propertyType/locality (`:650–655`) → empty for hospitality; `WORKED` set hard-codes `Site Visit Scheduled/Done`, `EOI Received` (`:42`).

### Leads list — `app/dashboard/leads/page.tsx`
- **Data/scoping:** 🟡 `/api/crm/leads?limit=200`, workspace-scoped (`app/api/crm/leads/route.ts:67–78`). Stat cards computed from the unfiltered first-load snapshot `baseLeads`.
- **Niche:** ❌ CSV export header `Property Type` (~line 644); table column `PROJECT` (~line 700).

### Leads detail — `app/dashboard/leads/[id]/page.tsx`
- **Niche:** 🟡 **Best surface** — renders custom fields through `customFieldLabel(lead.industry, key)` (~line 1395), so hospitality fields (Contact Person, Website, PMS, Next Steps) show correctly. **But** stage descriptions are real-estate hardcoded: `Warm: 'VM / OBM / SV done'`, `Hot: 'EOI received'`, `Closed: 'Deals — EOI paid'` (`:262–266`), and activity icons assume site visits (`:237–238`).

### Outreach / Broadcast — `app/dashboard/outreach/broadcast/page.tsx` + `app/api/outreach/broadcast/route.ts`
- **Niche (templates):** ❌ All 5 templates are real-estate (`page.tsx:79–85`), verbatim:
  - `"A new property in {{city}} matches what you're looking for, within your budget."`
  - `"we're organising a site visit this weekend for a project in {{city}}"`
  - `"festive offers on select projects in {{city}}… ones that fit your budget"`
  - `"new launches and price revisions in the areas you were looking at"`
  - `"checking in on your property search in {{city}}"`
  These are unusable for a restaurant/D2C audience.
- **The "67 vs 225" count:** 🟡 **Explained, not a logic bug, but a UX/scoping landmine.** `total` = leads matching filters; `reachable` = subset with a valid 10/12-digit Indian mobile via `normalisePhone` (`route.ts:84–87, 36–42`). Hospitality sheets often store landlines/no mobile → ~67 reachable of 225. The UI does label "N skipped, no valid mobile." The deeper issue: **broadcast scopes by `agent_id` only** (`route.ts:30`) while the Leads list scopes by **`workspace_id`** — so a team owner sees a *different lead universe* here than on the Leads page.

### Tasks — `app/dashboard/tasks/page.tsx` + `app/api/crm/tasks/route.ts`
- **Data/scoping:** ✅ `lead_tasks` inner-joined to `leads`, scoped by `getVisibleAgentIds` (`route.ts:34`). Workspace-aware.
- **Niche:** ❌ Task types hardcode `Site Visit`, `Send Brochure` (`page.tsx:57–70`); placeholder `"Call back about the 3BHK in Baner"` (~line 567).

### AI Advisor — `app/api/ai-assistant/route.ts` + `app/dashboard/advisor/page.tsx`
- **Live:** ✅ Real Anthropic Claude call, streaming, 20 msg/min (`route.ts:9, 293, 329`).
- **Scoping:** 🟡 Scopes by `agent_id` (`route.ts:132`) — again inconsistent with the workspace-scoped Leads list.
- **Niche:** ❌ System prompt (`route.ts:206–260`) opens *"You are the AI Advisor inside LeadGap, a CRM for **real estate agents, brokers and developers in India**."* Mode rules assume a **site visit** is the ask (`:198–203`); welcome tiles use `CurrencyInr`/"Open pipeline" (`advisor/page.tsx:773`). **It never reads `leads.industry` or `custom_fields`** — so for a hospitality lead it will invent property/budget/site-visit advice.

---

## 3. Data-Sync Matrix — "do all surfaces agree?"

| Surface | Source | Scoping key | Agrees? |
|---|---|---|---|
| Dashboard | hardcoded demo | none | ❌ ignores real data entirely |
| Insights | live leads + (demo acts if <5) | `getVisibleAgentIds` (workspace) | 🟡 fabricated activities under threshold |
| Today | `/api/crm/leads?limit=200` | `getVisibleWorkspaceIds` | 🟡 200-cap; gap faked |
| Leads list | `/api/crm/leads?limit=200` | `getVisibleWorkspaceIds` | ✅ baseline |
| Broadcast | `leads` limit 1000 | **`agent_id` only** | ❌ different universe for team owners; `reachable` ≠ total |
| Advisor | `leads` | **`agent_id` only** | ❌ different universe for team owners |
| Activity feed (`/api/crm/activities`) | `lead_activities`→leads | `getVisibleAgentIds` | 🟡 mixes agent-id and workspace models |
| Per-lead activities (`/api/crm/leads/[id]/activities`) | `lead_activities` | **`agent_id = userId`** | ❌ team owner can't log on a member's lead |

**Root cause:** two parallel isolation models coexist — the newer `workspace_id` model (`getVisibleWorkspaceIds`) and the legacy `agent_id` filter — and different routes pick different ones. Counts and permissions diverge the moment a team workspace exists.

---

## 4. Historical Follow-up Backfill — what a script must map

The imported hospitality `custom_fields` hold a real, if flat, history. To make the gap/cold engine and Today view meaningful, a one-time backfill should synthesize `lead_activities` rows (chronologically) and then recompute status + gap. Proposed mapping:

| Source `custom_fields` key (verbatim header) | → `lead_activities` row | `activity_type` | `created_at` | `activity_data` |
|---|---|---|---|---|
| `First Call Date` (+ `First Call Notes`) | first touch | `Call Made` (outcome `Connected` if notes present, else `No Response`) | the date | `{notes}` |
| `2nd Follow-up Date` (+ notes) | follow-up | `Call Made` / `WhatsApp Sent` (infer from notes) | the date | `{notes}` |
| `3rd Follow-up Date` (+ notes) | follow-up | same inference | the date | `{notes}` |
| `Meeting Scheduled At` | milestone | `Site Visit Scheduled` → (after rename) niche `Meeting Scheduled` | the date | `{notes}` |
| `Attempted` (count/flag) | seed `failed_contact_attempts` | — | — | increments NC counter |
| `Next Step` | current follow-up | `Follow Up Set` + set `follow_up_date` | parse date if present | `{notes: nextStep}` |
| `Status` (their free-text) | map to canonical via migration-006 rules | — | — | sets `leads.status` as a floor |

After inserting rows, the script must: (1) set `last_contact_at` = max qualifying activity date, (2) replay `resolveLeadState` (or set status directly from mapped `Status`), (3) compute `gap_days`/`rescue_priority`/`decay_flagged`. **This backfill is the prerequisite that makes Today/Insights/cold-detection real for the 225 existing leads** — without it they are all "New, zero history."

---

## 5. Migration/Schema Drift Note

The numbered `supabase-migration-00*.sql` files do **not** contain the `industry`/`custom_fields` columns, the gap columns, or the Hold columns. Only `supabase-full-setup.sql` defines `custom_fields`/`industry` (`:154–155`). The live DB evidently matches `full-setup.sql`. So:
- `industry` + `custom_fields`: **exist live**, but are **not in the numbered migration chain** (reproducibility risk).
- `gap_days`, `rescue_priority`, `decay_flagged`, `last_contact_at`, `follow_up_date`(on leads), `hold_until`, `hold_reason`, `hold_previous_status`: **exist nowhere**, yet are written by code (silent no-ops / the Hold crash).
- `leads_status_check` must gain `'Hold'` before Hold can work (`supabase-full-setup.sql:168`).

---

## 6. Prioritized Fix List (see commit backlog / final summary for P0–P2 ordering)

The authoritative P0/P1/P2 list with file:line is delivered alongside this document. Headlines:
- **P0:** add gap/hold/follow-up columns + `'Hold'` to the status constraint; write `last_contact_at`+gap on every activity; backfill the 225 leads' history; make the Dashboard read live data; stop injecting demo activities into Insights for real workspaces.
- **P1:** niche-parameterize Broadcast templates, Advisor system prompt (read `industry`/`custom_fields`), Today/leads copy, task types; unify scoping on `workspace_id` across Broadcast/Advisor/per-lead-activities.
- **P2:** niche-aware intent scoring; rename real-estate activity/stage labels per niche; nightly gap/hold-expiry cron; distinct `Status Changed` audit rows.
