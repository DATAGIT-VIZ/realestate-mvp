-- ═══════════════════════════════════════════════════════════════════════════════
-- Lead Gap CRM (Vya Pulse) — CONSOLIDATED FULL SETUP
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- Single, idempotent, dependency-ordered setup script for a BRAND-NEW, EMPTY
-- Supabase Postgres database. Running this once creates everything the app and
-- its migrations expect, with no errors. Safe to re-run (CREATE ... IF NOT EXISTS,
-- CREATE OR REPLACE, ADD COLUMN IF NOT EXISTS, DROP POLICY/TRIGGER IF EXISTS).
--
-- Consolidates and reconciles:
--   • supabase-schema.sql (16 base tables)
--   • scripts/create-*.sql (deals/team/notifications/properties/portal-leads/
--                           reports/sequences/billing) — superset of columns taken
--   • supabase-migration-001..012.sql (002/007/010 empty or garbage → ignored;
--                                      003 truncated → fixed below)
--   • lead_tasks, brochures, crm_activities — reconstructed from app usage since no
--     SQL file ever defined them.
--
-- KEY RECONCILIATIONS / FIXES
--   • leads.status DEFAULT changed from 'new' → 'New' to match migration 006 CHECK
--     ('New','Cold','Warm','Hot','Closed','Disqualified').
--   • migration 003 truncated statement completed as:
--       ALTER TABLE team_members DROP CONSTRAINT IF EXISTS team_members_manager_id_fkey;
--   • lead_tasks reconstructed (see section 5) — status default 'Pending',
--     CHECK (Pending/Done/Cancelled); source CHECK (self/assigned).
--   • deals.stage CHECK uses the superset: new/site_visit/negotiation/token_paid/
--     won/lost; deals.deal_value NUMERIC; deals.lost_reason added.
--   • auth.users FK constraints on user-scoped columns are DROPPED (migrations
--     001/003) — the app enforces scoping in code and uses a dev-bypass UUID.
--   • RLS policies use the FINAL workspace-based versions from migration 012
--     (the superseded agent-based policies from schema.sql are NOT created).
--   • Backfill UPDATEs (migration 006 step 1-2, migration 012 section 9) are
--     intentionally OMITTED — a fresh DB has no existing rows. The handle_new_user
--     trigger (which also creates a workspace) IS kept.
--
-- DOES NOT: connect to any DB, COPY, pg_read_file, or OS-level calls.
-- ═══════════════════════════════════════════════════════════════════════════════


-- ─────────────────────────────────────────────────────────────────────────────
-- 0. Extensions
-- ─────────────────────────────────────────────────────────────────────────────
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";


-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Shared functions (defined before any table/trigger that uses them)
-- ─────────────────────────────────────────────────────────────────────────────

-- 1a. Auto-update updated_at column
CREATE OR REPLACE FUNCTION touch_updated_at()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$;

-- 1b. CS ID — atomic sequence (CS00001, CS00042, …)
CREATE SEQUENCE IF NOT EXISTS cs_id_seq START 1;

CREATE OR REPLACE FUNCTION assign_cs_id()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.cs_id IS NULL THEN
    NEW.cs_id := 'CS' || LPAD(nextval('cs_id_seq')::TEXT, 5, '0');
  END IF;
  RETURN NEW;
END;
$$;


-- ─────────────────────────────────────────────────────────────────────────────
-- 2. profiles  (auto-created on signup via auth trigger in section 16)
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS profiles (
  id           UUID PRIMARY KEY REFERENCES auth.users ON DELETE CASCADE,
  email        TEXT NOT NULL,
  full_name    TEXT,
  company_name TEXT,
  phone        TEXT,
  role         TEXT NOT NULL DEFAULT 'agent'
                 CHECK (role IN ('admin', 'manager', 'agent')),
  created_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE OR REPLACE TRIGGER profiles_updated_at
  BEFORE UPDATE ON profiles
  FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

ALTER TABLE profiles ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "profiles_own_row" ON profiles;
CREATE POLICY "profiles_own_row" ON profiles
  FOR ALL USING (auth.uid() = id);


-- ─────────────────────────────────────────────────────────────────────────────
-- 3. leads  (CS ID auto-assigned; mirrors Twenty.com contacts)
--    Includes all columns added by migrations 001/004/005/006/009/011/012.
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS leads (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  agent_id           UUID,                  -- FK to auth.users dropped (dev-bypass); scoped in app

  -- Identity
  cs_id              TEXT UNIQUE,           -- auto: CS00001 …
  name               TEXT NOT NULL,
  email              TEXT,
  phone              TEXT,
  city               TEXT,                  -- migration 001

  -- Qualification
  source             TEXT,
  property_type      TEXT,
  locations          JSONB    DEFAULT '[]',
  budget_min         BIGINT,
  budget_max         BIGINT,
  timeline           TEXT,
  intent_score       INT      DEFAULT 0 CHECK (intent_score BETWEEN 0 AND 100),

  -- Lifecycle  (default 'New' to match migration 006 CHECK)
  status             TEXT     NOT NULL DEFAULT 'New',
  client_type        TEXT     CHECK (client_type IN
                       ('Individual','Channel Partner','Agent','Interior Designer')),

  -- Traceability
  portal_lead_id     TEXT,
  twenty_id          TEXT,

  -- Assignment (migration 004)
  assigned_to        UUID,
  assigned_at        TIMESTAMPTZ,

  -- Import (migration 005)
  import_batch_id    UUID,                  -- FK added after import_batches exists (section 11)
  tags               TEXT[]  NOT NULL DEFAULT '{}',

  -- Lead-status counters & call outcome (migrations 006/009)
  failed_contact_attempts INTEGER NOT NULL DEFAULT 0,
  last_disposition   TEXT,
  last_call_outcome  TEXT
                       CONSTRAINT leads_last_call_outcome_check
                       CHECK (last_call_outcome IN ('connected', 'nca', 'invalid_number', NULL)),

  -- Admin escalation (migration 011)
  escalated          BOOLEAN NOT NULL DEFAULT false,

  -- Workspace isolation (migration 012) — FK added after workspaces exists (section 14)
  workspace_id       UUID,

  -- Multi-niche support (real estate / hospitality / D2C)
  custom_fields      JSONB   NOT NULL DEFAULT '{}',  -- unmapped import columns, preserved verbatim
  industry           TEXT,                           -- 'Real Estate' | 'Hospitality' | 'D2C' | ...
  deal_value         NUMERIC,                          -- estimated service deal/contract value (₹)

  -- Gap / cold engine + Hold (LIFECYCLE_SPEC + GAP_ENGINE_SPEC)
  last_contact_at      TIMESTAMPTZ,
  follow_up_date       TIMESTAMPTZ,
  gap_days             INTEGER,
  rescue_priority      INTEGER,
  decay_flagged        BOOLEAN NOT NULL DEFAULT false,
  hold_until           TIMESTAMPTZ,
  hold_reason          TEXT,
  hold_previous_status TEXT,

  -- Timestamps
  first_contact_date TIMESTAMPTZ DEFAULT NOW(),
  last_activity_date TIMESTAMPTZ DEFAULT NOW(),
  created_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Status CHECK (migration 006). Added separately so a re-run can refresh it.
ALTER TABLE leads DROP CONSTRAINT IF EXISTS leads_status_check;
ALTER TABLE leads
  ADD CONSTRAINT leads_status_check
  CHECK (status IN ('New', 'Cold', 'Warm', 'Hot', 'Closed', 'Disqualified', 'Hold'));

DROP TRIGGER IF EXISTS leads_cs_id ON leads;
CREATE TRIGGER leads_cs_id
  BEFORE INSERT ON leads
  FOR EACH ROW EXECUTE FUNCTION assign_cs_id();

CREATE OR REPLACE TRIGGER leads_updated_at
  BEFORE UPDATE ON leads
  FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

CREATE UNIQUE INDEX IF NOT EXISTS idx_leads_cs_id        ON leads(cs_id);
CREATE        INDEX IF NOT EXISTS idx_leads_agent        ON leads(agent_id);
CREATE        INDEX IF NOT EXISTS idx_leads_phone        ON leads(phone);
CREATE        INDEX IF NOT EXISTS idx_leads_status       ON leads(status);
CREATE        INDEX IF NOT EXISTS idx_leads_intent       ON leads(intent_score DESC);
CREATE        INDEX IF NOT EXISTS idx_leads_twenty       ON leads(twenty_id);
CREATE        INDEX IF NOT EXISTS idx_leads_created      ON leads(created_at DESC);
CREATE        INDEX IF NOT EXISTS idx_leads_portal_id    ON leads(portal_lead_id);
CREATE        INDEX IF NOT EXISTS idx_leads_assigned_to  ON leads(assigned_to);
CREATE        INDEX IF NOT EXISTS idx_leads_unassigned   ON leads(created_at) WHERE assigned_to IS NULL;
CREATE        INDEX IF NOT EXISTS idx_leads_batch        ON leads(import_batch_id);
CREATE        INDEX IF NOT EXISTS idx_leads_tags         ON leads USING gin(tags);
CREATE        INDEX IF NOT EXISTS idx_leads_last_disposition  ON leads(last_disposition);
CREATE        INDEX IF NOT EXISTS idx_leads_last_call_outcome ON leads(last_call_outcome);
CREATE        INDEX IF NOT EXISTS leads_escalated_idx    ON leads(escalated) WHERE escalated = true;
CREATE        INDEX IF NOT EXISTS idx_leads_workspace    ON leads(workspace_id);
CREATE        INDEX IF NOT EXISTS idx_leads_custom_fields ON leads USING gin(custom_fields);
CREATE        INDEX IF NOT EXISTS idx_leads_industry      ON leads(industry);

COMMENT ON COLUMN leads.escalated IS
  'When true, this lead is visible in admin Priority Follow Up regardless of agent ownership';

ALTER TABLE leads ENABLE ROW LEVEL SECURITY;  -- final policy created in section 15


-- ─────────────────────────────────────────────────────────────────────────────
-- 4. lead_activities  (agent-attributed — powers real Activity Score)
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS lead_activities (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id       UUID REFERENCES leads(id) ON DELETE CASCADE,
  agent_id      UUID,                       -- FK to auth.users dropped (dev-bypass)
  activity_type TEXT NOT NULL,              -- call | whatsapp | email | site_visit | property_viewed | note
  activity_data JSONB NOT NULL DEFAULT '{}',
  workspace_id  UUID,                       -- migration 012; FK added in section 14
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_la_lead      ON lead_activities(lead_id,  created_at DESC);
CREATE INDEX IF NOT EXISTS idx_la_agent     ON lead_activities(agent_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_la_type      ON lead_activities(activity_type);
CREATE INDEX IF NOT EXISTS idx_la_workspace ON lead_activities(workspace_id);

ALTER TABLE lead_activities ENABLE ROW LEVEL SECURITY;  -- final policy in section 15


-- ─────────────────────────────────────────────────────────────────────────────
-- 5. lead_tasks  (RECONSTRUCTED — never defined by any SQL file)
--    Columns inferred from app usage:
--      app/api/crm/tasks/route.ts
--      app/api/crm/leads/[id]/tasks/route.ts
--      app/api/crm/leads/[id]/tasks/[taskId]/route.ts
--      app/api/ai/workflows/route.ts, app/api/ai-assistant/route.ts
--    plus migration 008 (created_by, source) and migration 012 (workspace_id).
--    status default 'Pending' (code filters .eq('status','Pending') and never
--    sends status on insert); allowed Pending/Done/Cancelled.
--    source default 'self'; allowed self/assigned (migration 008).
--    task_type default 'Follow Up', priority default 'Medium' (free text in app).
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS lead_tasks (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id      UUID NOT NULL REFERENCES leads(id) ON DELETE CASCADE,
  title        TEXT NOT NULL,
  task_type    TEXT NOT NULL DEFAULT 'Follow Up',
  due_date     TIMESTAMPTZ NOT NULL,
  priority     TEXT NOT NULL DEFAULT 'Medium',
  notes        TEXT,
  status       TEXT NOT NULL DEFAULT 'Pending'
                 CONSTRAINT lead_tasks_status_check CHECK (status IN ('Pending', 'Done', 'Cancelled')),
  assigned_to  UUID,                        -- team_members.id (no FK; app-enforced)
  created_by   UUID,                        -- team_members.id (migration 008; no FK)
  source       TEXT NOT NULL DEFAULT 'self'
                 CONSTRAINT lead_tasks_source_check CHECK (source IN ('self', 'assigned')),
  workspace_id UUID,                        -- migration 012; FK added in section 14
  created_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE OR REPLACE TRIGGER lead_tasks_updated_at
  BEFORE UPDATE ON lead_tasks
  FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

CREATE INDEX IF NOT EXISTS idx_lead_tasks_lead        ON lead_tasks(lead_id);
CREATE INDEX IF NOT EXISTS idx_lead_tasks_due         ON lead_tasks(due_date);
CREATE INDEX IF NOT EXISTS idx_lead_tasks_assigned_to ON lead_tasks(assigned_to);
CREATE INDEX IF NOT EXISTS idx_lead_tasks_created_by  ON lead_tasks(created_by);
CREATE INDEX IF NOT EXISTS idx_lead_tasks_source      ON lead_tasks(source);
CREATE INDEX IF NOT EXISTS idx_lead_tasks_status      ON lead_tasks(status);
CREATE INDEX IF NOT EXISTS idx_lt_workspace           ON lead_tasks(workspace_id);

ALTER TABLE lead_tasks ENABLE ROW LEVEL SECURITY;  -- final policy in section 15


-- ─────────────────────────────────────────────────────────────────────────────
-- 6. team_members  (agents managed by an admin user)
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS team_members (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  manager_id       UUID,                    -- FK to auth.users dropped (migration 003; dev-bypass)
  name             TEXT NOT NULL,
  email            TEXT,
  phone            TEXT,
  role             TEXT NOT NULL DEFAULT 'agent'
                     CHECK (role IN ('admin','manager','agent')),
  specialty_cities TEXT[] DEFAULT '{}',
  specialty_types  TEXT[] DEFAULT '{}',
  monthly_target   INT    DEFAULT 5,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- migration 003 (truncated in source; intent restored here)
ALTER TABLE team_members DROP CONSTRAINT IF EXISTS team_members_manager_id_fkey;

CREATE INDEX IF NOT EXISTS idx_team_manager ON team_members(manager_id);

ALTER TABLE team_members ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "tm_manager_own" ON team_members;
CREATE POLICY "tm_manager_own" ON team_members
  FOR ALL USING (manager_id = auth.uid());


-- ─────────────────────────────────────────────────────────────────────────────
-- 7. deals  (pipeline — superset of schema.sql + scripts/create-deals.sql)
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS deals (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id        UUID,                      -- FK to auth.users dropped (dev-bypass)
  lead_name      TEXT NOT NULL,
  lead_phone     TEXT,
  twenty_lead_id TEXT,
  property_name  TEXT,
  property_type  TEXT,
  locality       TEXT,
  city           TEXT,
  deal_value     NUMERIC,                   -- INR (rupees)
  stage          TEXT NOT NULL DEFAULT 'new'
                   CONSTRAINT deals_stage_check
                   CHECK (stage IN ('new','site_visit','negotiation','token_paid','won','lost')),
  assigned_to    TEXT,                      -- agent name (denormalized)
  expected_close DATE,
  source_portal  TEXT,
  notes          TEXT,
  lost_reason    TEXT,                      -- scripts/create-deals.sql
  created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE OR REPLACE TRIGGER deals_updated_at
  BEFORE UPDATE ON deals
  FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

CREATE INDEX IF NOT EXISTS idx_deals_user  ON deals(user_id);
CREATE INDEX IF NOT EXISTS idx_deals_stage ON deals(stage);
CREATE INDEX IF NOT EXISTS idx_deals_close ON deals(expected_close);

ALTER TABLE deals ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "deals_user_own" ON deals;
CREATE POLICY "deals_user_own" ON deals
  FOR ALL USING (user_id = auth.uid());


-- ─────────────────────────────────────────────────────────────────────────────
-- 8. properties / inventory  (Teams plan)
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS properties (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title            TEXT NOT NULL,
  type             TEXT,
  city             TEXT,
  locality         TEXT,
  area_sqft        NUMERIC,
  price            NUMERIC NOT NULL,
  bedrooms         INT,
  bathrooms        INT,
  floor            INT,
  total_floors     INT,
  possession_date  TEXT,                    -- "Q3 2026" or ISO date string (schema.sql = TEXT superset)
  developer        TEXT,
  rera_number      TEXT,
  description      TEXT,
  amenities        TEXT[] DEFAULT '{}',
  status           TEXT NOT NULL DEFAULT 'Available'
                     CHECK (status IN ('Available','Under Offer','Sold')),
  workspace_id     UUID,   -- scope inventory to the owner's workspace tree; FK wired in section 14
  created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_properties_workspace ON properties(workspace_id);

CREATE OR REPLACE TRIGGER properties_updated_at
  BEFORE UPDATE ON properties
  FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

CREATE INDEX IF NOT EXISTS idx_properties_city   ON properties(city);
CREATE INDEX IF NOT EXISTS idx_properties_status ON properties(status);
CREATE INDEX IF NOT EXISTS idx_properties_price  ON properties(price);

-- Accessed via admin/authenticated clients. RLS enabled with permissive policies
-- (matches scripts/create-properties.sql).
ALTER TABLE properties ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "properties_authenticated_full" ON properties;
CREATE POLICY "properties_authenticated_full" ON properties
  FOR ALL TO authenticated USING (true) WITH CHECK (true);
DROP POLICY IF EXISTS "properties_service_full" ON properties;
CREATE POLICY "properties_service_full" ON properties
  FOR ALL TO service_role USING (true) WITH CHECK (true);


-- ─────────────────────────────────────────────────────────────────────────────
-- 9. notifications  (follow-up reminders, new-lead alerts, morning digest)
--    body is nullable (schema.sql); user_id FK to auth.users dropped (migration 001).
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS notifications (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id       UUID,                        -- FK dropped (migration 001); nullable
  type          TEXT NOT NULL,
  title         TEXT NOT NULL,
  body          TEXT,
  lead_id       TEXT,                        -- Twenty.com person ID (nullable)
  read          BOOLEAN NOT NULL DEFAULT FALSE,
  scheduled_for TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_notif_user      ON notifications(user_id, scheduled_for DESC);
CREATE INDEX IF NOT EXISTS idx_notif_unread    ON notifications(user_id) WHERE read = FALSE;
CREATE INDEX IF NOT EXISTS idx_notif_scheduled ON notifications(scheduled_for) WHERE read = FALSE;

ALTER TABLE notifications ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "notif_own" ON notifications;
CREATE POLICY "notif_own" ON notifications
  FOR ALL USING (user_id IS NULL OR user_id = auth.uid());


-- ─────────────────────────────────────────────────────────────────────────────
-- 10. routing_rules  (portal/city/type → agent assignment)
--     user_id FK to auth.users dropped (dev-bypass); agent_id → team_members.
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS routing_rules (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     UUID,
  rule_type   TEXT NOT NULL,                -- source | city | property_type | score_above | client_type
  match_value TEXT,
  agent_id    UUID REFERENCES team_members(id) ON DELETE SET NULL,
  priority    INT NOT NULL DEFAULT 0,
  is_active   BOOLEAN NOT NULL DEFAULT TRUE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_rr_user   ON routing_rules(user_id, priority);
CREATE INDEX IF NOT EXISTS idx_rr_active ON routing_rules(user_id) WHERE is_active;

ALTER TABLE routing_rules ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "rr_user_own" ON routing_rules;
CREATE POLICY "rr_user_own" ON routing_rules
  FOR ALL USING (user_id = auth.uid());


-- ─────────────────────────────────────────────────────────────────────────────
-- 11. import_batches + mapping_profiles  (migration 005) + lead FK to batches
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS import_batches (
  id             UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id        UUID,
  file_name      TEXT        NOT NULL,
  status         TEXT        NOT NULL DEFAULT 'pending'
                             CHECK (status IN ('pending','processing','done','failed','undone')),
  dedup_strategy TEXT        NOT NULL DEFAULT 'skip'
                             CHECK (dedup_strategy IN ('skip','overwrite','merge')),
  total_rows     INTEGER     NOT NULL DEFAULT 0,
  inserted       INTEGER     NOT NULL DEFAULT 0,
  skipped        INTEGER     NOT NULL DEFAULT 0,
  merged         INTEGER     NOT NULL DEFAULT 0,
  failed         INTEGER     NOT NULL DEFAULT 0,
  mapping        JSONB,
  defaults       JSONB,
  error_report   JSONB,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  completed_at   TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_import_batches_user ON import_batches(user_id, created_at DESC);

CREATE TABLE IF NOT EXISTS mapping_profiles (
  id         UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id    UUID,
  name       TEXT        NOT NULL,
  mapping    JSONB       NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_mapping_profiles_user ON mapping_profiles(user_id);

-- Wire leads.import_batch_id → import_batches (defined on leads in section 3 w/o FK)
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.table_constraints
    WHERE constraint_name = 'leads_import_batch_id_fkey' AND table_name = 'leads'
  ) THEN
    ALTER TABLE leads
      ADD CONSTRAINT leads_import_batch_id_fkey
      FOREIGN KEY (import_batch_id) REFERENCES import_batches(id) ON DELETE SET NULL;
  END IF;
END $$;


-- ─────────────────────────────────────────────────────────────────────────────
-- 12. sequences / sequence_steps / sequence_enrollments
--     Superset of schema.sql + scripts/create-sequences.sql:
--       • sequence_steps.channel CHECK adds 'note'; template_name added
--       • sequence_enrollments.status CHECK superset: active/paused/completed/
--         cancelled/stopped; enrolled_at added
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS sequences (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name        TEXT NOT NULL,
  description TEXT,
  active      BOOLEAN NOT NULL DEFAULT TRUE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS sequence_steps (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sequence_id   UUID NOT NULL REFERENCES sequences(id) ON DELETE CASCADE,
  step_order    INT  NOT NULL DEFAULT 0,
  delay_days    INT  NOT NULL DEFAULT 0,
  channel       TEXT NOT NULL CHECK (channel IN ('whatsapp','call_reminder','email','note')),
  template_name TEXT,                        -- Interakt template (scripts/create-sequences.sql)
  message_body  TEXT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (sequence_id, step_order)
);

CREATE INDEX IF NOT EXISTS idx_seq_steps ON sequence_steps(sequence_id, step_order);

CREATE TABLE IF NOT EXISTS sequence_enrollments (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  sequence_id    UUID NOT NULL REFERENCES sequences(id) ON DELETE CASCADE,
  lead_id        TEXT NOT NULL,              -- Twenty.com person ID
  lead_name      TEXT,
  lead_phone     TEXT,
  current_step   INT  NOT NULL DEFAULT 0,
  status         TEXT NOT NULL DEFAULT 'active'
                   CHECK (status IN ('active','paused','completed','cancelled','stopped')),
  enrolled_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  next_fire_at   TIMESTAMPTZ,
  completed_at   TIMESTAMPTZ,
  stopped_reason TEXT,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (sequence_id, lead_id)
);

CREATE INDEX IF NOT EXISTS idx_se_lead ON sequence_enrollments(lead_id);
CREATE INDEX IF NOT EXISTS idx_se_due  ON sequence_enrollments(next_fire_at) WHERE status = 'active';
CREATE INDEX IF NOT EXISTS idx_se_seq  ON sequence_enrollments(sequence_id);

-- Permissive RLS (scripts/create-sequences.sql — accessed via admin/authenticated)
ALTER TABLE sequences            ENABLE ROW LEVEL SECURITY;
ALTER TABLE sequence_steps       ENABLE ROW LEVEL SECURITY;
ALTER TABLE sequence_enrollments ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "seq_auth_full" ON sequences;
DROP POLICY IF EXISTS "seq_steps_auth_full" ON sequence_steps;
DROP POLICY IF EXISTS "seq_enroll_auth_full" ON sequence_enrollments;
CREATE POLICY "seq_auth_full"        ON sequences            FOR ALL TO authenticated USING (true) WITH CHECK (true);
CREATE POLICY "seq_steps_auth_full"  ON sequence_steps       FOR ALL TO authenticated USING (true) WITH CHECK (true);
CREATE POLICY "seq_enroll_auth_full" ON sequence_enrollments FOR ALL TO authenticated USING (true) WITH CHECK (true);

DROP POLICY IF EXISTS "seq_svc_full" ON sequences;
DROP POLICY IF EXISTS "seq_steps_svc_full" ON sequence_steps;
DROP POLICY IF EXISTS "seq_enroll_svc_full" ON sequence_enrollments;
CREATE POLICY "seq_svc_full"        ON sequences            FOR ALL TO service_role USING (true) WITH CHECK (true);
CREATE POLICY "seq_steps_svc_full"  ON sequence_steps       FOR ALL TO service_role USING (true) WITH CHECK (true);
CREATE POLICY "seq_enroll_svc_full" ON sequence_enrollments FOR ALL TO service_role USING (true) WITH CHECK (true);


-- ─────────────────────────────────────────────────────────────────────────────
-- 13. shared_calculations / portal_leads / saved_reports / subscriptions /
--     billing_events / brochures / crm_activities
-- ─────────────────────────────────────────────────────────────────────────────

-- 13a. shared_calculations  (public share links — no RLS by design)
CREATE TABLE IF NOT EXISTS shared_calculations (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  agent_id        TEXT,
  lead_id         TEXT,
  calculator_type TEXT NOT NULL,             -- emi | roi | affordability | rental_yield
  input_data      JSONB NOT NULL DEFAULT '{}',
  views_count     INT  NOT NULL DEFAULT 0,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_sc_agent ON shared_calculations(agent_id);
CREATE INDEX IF NOT EXISTS idx_sc_type  ON shared_calculations(calculator_type);

-- 13b. portal_leads  (webhook ingestion log)
CREATE TABLE IF NOT EXISTS portal_leads (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  source_portal    TEXT NOT NULL,
  raw_payload      JSONB NOT NULL DEFAULT '{}',
  parsed_contact   JSONB,
  ingestion_status TEXT NOT NULL DEFAULT 'created'
                     CHECK (ingestion_status IN ('created','duplicate','failed')),
  contact_id       TEXT,
  contact_name     TEXT,
  contact_phone    TEXT,
  error_message    TEXT,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_pl_portal ON portal_leads(source_portal, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_pl_status ON portal_leads(ingestion_status);
CREATE INDEX IF NOT EXISTS idx_pl_phone  ON portal_leads(contact_phone);

ALTER TABLE portal_leads ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "portal_leads_auth_read" ON portal_leads;
CREATE POLICY "portal_leads_auth_read" ON portal_leads
  FOR SELECT TO authenticated USING (true);
DROP POLICY IF EXISTS "portal_leads_svc_insert" ON portal_leads;
CREATE POLICY "portal_leads_svc_insert" ON portal_leads
  FOR INSERT TO service_role WITH CHECK (true);

-- 13c. saved_reports
CREATE TABLE IF NOT EXISTS saved_reports (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id    UUID,
  name       TEXT NOT NULL,
  config     JSONB NOT NULL DEFAULT '{}',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_sr_user ON saved_reports(user_id);

ALTER TABLE saved_reports ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "sr_user_own" ON saved_reports;
CREATE POLICY "sr_user_own" ON saved_reports
  FOR ALL USING (user_id = auth.uid());

-- 13d. subscriptions  (Razorpay — superset of schema.sql + create-billing.sql)
CREATE TABLE IF NOT EXISTS subscriptions (
  id                       UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id                  UUID NOT NULL UNIQUE,  -- FK to auth.users dropped (dev-bypass)
  plan                     TEXT NOT NULL DEFAULT 'pro',
  status                   TEXT NOT NULL DEFAULT 'active'
                             CHECK (status IN ('active','past_due','cancelled','trialing','halted')),
  razorpay_subscription_id TEXT UNIQUE,
  razorpay_customer_id     TEXT,                  -- scripts/create-billing.sql
  current_period_start     TIMESTAMPTZ,
  current_period_end       TIMESTAMPTZ,
  trial_end                TIMESTAMPTZ,           -- scripts/create-billing.sql
  cancel_at_period_end     BOOLEAN NOT NULL DEFAULT FALSE,
  cancelled_at             TIMESTAMPTZ,
  created_at               TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at               TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE OR REPLACE TRIGGER subscriptions_updated_at
  BEFORE UPDATE ON subscriptions
  FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

CREATE INDEX IF NOT EXISTS idx_subs_user ON subscriptions(user_id);
CREATE INDEX IF NOT EXISTS idx_subs_rzp  ON subscriptions(razorpay_subscription_id);

ALTER TABLE subscriptions ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "subs_user_own" ON subscriptions;
CREATE POLICY "subs_user_own" ON subscriptions
  FOR SELECT TO authenticated USING (user_id = auth.uid());
DROP POLICY IF EXISTS "subs_svc_full" ON subscriptions;
CREATE POLICY "subs_svc_full" ON subscriptions
  FOR ALL TO service_role USING (true) WITH CHECK (true);

-- 13e. billing_events  (raw Razorpay webhook log; amount BIGINT = paise superset)
CREATE TABLE IF NOT EXISTS billing_events (
  id                       UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id                  TEXT,              -- nullable; webhook may arrive before user lookup
  event_type               TEXT NOT NULL,
  razorpay_payment_id      TEXT,
  razorpay_subscription_id TEXT,
  amount                   BIGINT,            -- in paise (₹1 = 100)
  plan                     TEXT,
  payload                  JSONB NOT NULL DEFAULT '{}',
  created_at               TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_be_user ON billing_events(user_id);
CREATE INDEX IF NOT EXISTS idx_be_type ON billing_events(event_type, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_be_rzp  ON billing_events(razorpay_subscription_id);

ALTER TABLE billing_events ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "be_svc_full" ON billing_events;
CREATE POLICY "be_svc_full" ON billing_events
  FOR ALL TO service_role USING (true) WITH CHECK (true);

-- 13f. brochures  (RECONSTRUCTED from app/api/brochures/* — no SQL file defined it)
--      Columns from insert payloads: name, project_name, file_url, file_name,
--      file_size, file_type ('pdf' | 'image'). Accessed via admin client only.
CREATE TABLE IF NOT EXISTS brochures (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name         TEXT NOT NULL,
  project_name TEXT,
  file_url     TEXT NOT NULL,
  file_name    TEXT NOT NULL,
  file_size    BIGINT,
  file_type    TEXT CHECK (file_type IN ('pdf','image')),
  created_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_brochures_created ON brochures(created_at DESC);

-- 13g. crm_activities  (RECONSTRUCTED from app/api/email/send — no SQL file defined it)
--      Insert payload: lead_id, type, notes, outcome, follow_up_date, metadata.
--      lead_id is a Twenty.com person ID (TEXT) here, not a leads.id UUID → no FK.
CREATE TABLE IF NOT EXISTS crm_activities (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id        TEXT,
  type           TEXT,
  notes          TEXT,
  outcome        TEXT,
  follow_up_date TIMESTAMPTZ,
  metadata       JSONB NOT NULL DEFAULT '{}',
  created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_crm_activities_lead ON crm_activities(lead_id, created_at DESC);


-- ─────────────────────────────────────────────────────────────────────────────
-- 14. workspaces + workspace_invites  (migration 012) + wire workspace_id FKs
-- ─────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS workspaces (
  id                  UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id            UUID        NOT NULL REFERENCES auth.users ON DELETE CASCADE,
  name                TEXT        NOT NULL,
  plan                TEXT        NOT NULL DEFAULT 'solo'
                        CHECK (plan IN ('solo', 'team', 'agent')),
  parent_workspace_id UUID        REFERENCES workspaces(id) ON DELETE SET NULL,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE OR REPLACE TRIGGER workspaces_updated_at
  BEFORE UPDATE ON workspaces
  FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

CREATE UNIQUE INDEX IF NOT EXISTS idx_workspaces_owner  ON workspaces(owner_id);
CREATE        INDEX IF NOT EXISTS idx_workspaces_parent ON workspaces(parent_workspace_id);

ALTER TABLE workspaces ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "workspaces_visible" ON workspaces;
CREATE POLICY "workspaces_visible" ON workspaces
  FOR SELECT USING (
    owner_id = auth.uid()
    OR parent_workspace_id IN (SELECT id FROM workspaces WHERE owner_id = auth.uid())
  );

DROP POLICY IF EXISTS "workspaces_owner_write" ON workspaces;
CREATE POLICY "workspaces_owner_write" ON workspaces
  FOR ALL USING (owner_id = auth.uid());

CREATE TABLE IF NOT EXISTS workspace_invites (
  id            UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  workspace_id  UUID        NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
  email         TEXT        NOT NULL,
  role          TEXT        NOT NULL DEFAULT 'agent'
                              CHECK (role IN ('agent', 'manager')),
  token         TEXT        NOT NULL DEFAULT encode(gen_random_bytes(32), 'hex'),
  invited_by    UUID        REFERENCES auth.users ON DELETE SET NULL,
  invited_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  accepted_at   TIMESTAMPTZ,
  expires_at    TIMESTAMPTZ NOT NULL DEFAULT (NOW() + INTERVAL '7 days'),
  status        TEXT        NOT NULL DEFAULT 'pending'
                              CHECK (status IN ('pending', 'accepted', 'expired', 'revoked'))
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_wi_token     ON workspace_invites(token);
CREATE        INDEX IF NOT EXISTS idx_wi_email     ON workspace_invites(email);
CREATE        INDEX IF NOT EXISTS idx_wi_workspace ON workspace_invites(workspace_id);

ALTER TABLE workspace_invites ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "wi_admin_manage" ON workspace_invites;
CREATE POLICY "wi_admin_manage" ON workspace_invites
  FOR ALL USING (
    workspace_id IN (SELECT id FROM workspaces WHERE owner_id = auth.uid())
  );

DROP POLICY IF EXISTS "wi_invitee_read" ON workspace_invites;
CREATE POLICY "wi_invitee_read" ON workspace_invites
  FOR SELECT USING (true);  -- token is the auth mechanism; app layer validates

-- Wire the workspace_id FKs declared earlier on leads / lead_activities / lead_tasks
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.table_constraints
                 WHERE constraint_name = 'leads_workspace_id_fkey' AND table_name = 'leads') THEN
    ALTER TABLE leads ADD CONSTRAINT leads_workspace_id_fkey
      FOREIGN KEY (workspace_id) REFERENCES workspaces(id) ON DELETE SET NULL;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM information_schema.table_constraints
                 WHERE constraint_name = 'lead_activities_workspace_id_fkey' AND table_name = 'lead_activities') THEN
    ALTER TABLE lead_activities ADD CONSTRAINT lead_activities_workspace_id_fkey
      FOREIGN KEY (workspace_id) REFERENCES workspaces(id) ON DELETE SET NULL;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM information_schema.table_constraints
                 WHERE constraint_name = 'lead_tasks_workspace_id_fkey' AND table_name = 'lead_tasks') THEN
    ALTER TABLE lead_tasks ADD CONSTRAINT lead_tasks_workspace_id_fkey
      FOREIGN KEY (workspace_id) REFERENCES workspaces(id) ON DELETE SET NULL;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM information_schema.table_constraints
                 WHERE constraint_name = 'properties_workspace_id_fkey' AND table_name = 'properties') THEN
    ALTER TABLE properties ADD CONSTRAINT properties_workspace_id_fkey
      FOREIGN KEY (workspace_id) REFERENCES workspaces(id) ON DELETE SET NULL;
  END IF;
END $$;


-- ─────────────────────────────────────────────────────────────────────────────
-- 15. Workspace helper functions + FINAL workspace-based RLS policies (migration 012)
--     These supersede the agent-based policies that schema.sql defined for
--     leads / lead_activities — only the final versions are created here.
-- ─────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION get_my_workspace_id()
RETURNS UUID LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public AS $$
  SELECT id FROM workspaces WHERE owner_id = auth.uid() LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION get_visible_workspace_ids()
RETURNS SETOF UUID LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public AS $$
BEGIN
  RETURN QUERY SELECT id FROM workspaces WHERE owner_id = auth.uid();
  RETURN QUERY
    SELECT w.id FROM workspaces w
    WHERE w.parent_workspace_id IN (
      SELECT id FROM workspaces WHERE owner_id = auth.uid() AND plan = 'team'
    );
END;
$$;

-- leads — final workspace policy
DROP POLICY IF EXISTS "leads_agent_own" ON leads;
DROP POLICY IF EXISTS "leads_workspace" ON leads;
CREATE POLICY "leads_workspace" ON leads
  FOR ALL USING (
    workspace_id IN (SELECT get_visible_workspace_ids())
    OR (workspace_id IS NULL AND agent_id = auth.uid())
    OR (workspace_id IS NULL AND EXISTS (
      SELECT 1 FROM profiles WHERE id = auth.uid() AND role IN ('admin','manager')
    ))
  );

-- lead_activities — final workspace policy
DROP POLICY IF EXISTS "la_agent_own" ON lead_activities;
DROP POLICY IF EXISTS "la_workspace" ON lead_activities;
CREATE POLICY "la_workspace" ON lead_activities
  FOR ALL USING (
    workspace_id IN (SELECT get_visible_workspace_ids())
    OR (workspace_id IS NULL AND agent_id = auth.uid())
    OR (workspace_id IS NULL AND EXISTS (
      SELECT 1 FROM profiles WHERE id = auth.uid() AND role IN ('admin','manager')
    ))
  );

-- lead_tasks — final workspace policy
DROP POLICY IF EXISTS "lt_agent_own" ON lead_tasks;
DROP POLICY IF EXISTS "lt_workspace" ON lead_tasks;
CREATE POLICY "lt_workspace" ON lead_tasks
  FOR ALL USING (
    workspace_id IN (SELECT get_visible_workspace_ids())
    OR workspace_id IS NULL
  );


-- ─────────────────────────────────────────────────────────────────────────────
-- 16. handle_new_user trigger  (creates profile AND solo workspace on signup)
--     Final version from migration 012.
-- ─────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION handle_new_user()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public AS $$
BEGIN
  -- 1. Profile row
  INSERT INTO public.profiles (id, email, full_name)
  VALUES (
    NEW.id,
    NEW.email,
    COALESCE(NEW.raw_user_meta_data ->> 'full_name', split_part(NEW.email, '@', 1))
  )
  ON CONFLICT (id) DO NOTHING;

  -- 2. Workspace row (solo by default)
  INSERT INTO public.workspaces (owner_id, name, plan)
  VALUES (
    NEW.id,
    COALESCE(
      NEW.raw_user_meta_data ->> 'company_name',
      NEW.raw_user_meta_data ->> 'full_name',
      split_part(NEW.email, '@', 1)
    ),
    'solo'
  )
  ON CONFLICT DO NOTHING;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION handle_new_user();


-- ─────────────────────────────────────────────────────────────────────────────
-- 17. accept_workspace_invite(token) + promote_to_team(name)  (migration 012)
-- ─────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION accept_workspace_invite(invite_token TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public AS $$
DECLARE
  v_invite    workspace_invites%ROWTYPE;
  v_workspace workspaces%ROWTYPE;
BEGIN
  SELECT * INTO v_invite
  FROM workspace_invites
  WHERE token = invite_token
    AND status = 'pending'
    AND expires_at > NOW()
    AND email = (SELECT email FROM auth.users WHERE id = auth.uid());

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'Invalid, expired, or already-used invite token');
  END IF;

  UPDATE workspaces
  SET plan = 'agent', parent_workspace_id = v_invite.workspace_id, updated_at = NOW()
  WHERE owner_id = auth.uid()
  RETURNING * INTO v_workspace;

  UPDATE profiles SET role = v_invite.role WHERE id = auth.uid();

  UPDATE workspace_invites
  SET status = 'accepted', accepted_at = NOW()
  WHERE id = v_invite.id;

  RETURN jsonb_build_object(
    'success', true,
    'workspace_id', v_workspace.id,
    'parent_workspace_id', v_workspace.parent_workspace_id,
    'plan', v_workspace.plan
  );
END;
$$;

CREATE OR REPLACE FUNCTION promote_to_team(workspace_name TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public AS $$
DECLARE
  v_workspace workspaces%ROWTYPE;
BEGIN
  UPDATE workspaces
  SET plan = 'team', name = COALESCE(workspace_name, name), updated_at = NOW()
  WHERE owner_id = auth.uid() AND plan = 'solo'
  RETURNING * INTO v_workspace;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'No solo workspace found for this user, or already on team plan');
  END IF;

  UPDATE profiles SET role = 'admin' WHERE id = auth.uid();

  RETURN jsonb_build_object('success', true, 'workspace_id', v_workspace.id, 'plan', v_workspace.plan);
END;
$$;


-- ─────────────────────────────────────────────────────────────────────────────
-- 18. team_pipeline_summary view  (migration 012 §10)
--     Created last — depends on workspaces, profiles, leads, lead_activities.
-- ─────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW team_pipeline_summary AS
SELECT
  w.id                                                    AS workspace_id,
  w.name                                                  AS agent_name,
  p.email                                                 AS agent_email,
  p.role                                                  AS agent_role,
  COUNT(l.id)                                             AS total_leads,
  COUNT(l.id) FILTER (WHERE l.status NOT IN ('Won','Lost','NC','Closed')) AS active_leads,
  COUNT(l.id) FILTER (WHERE l.status IN ('Won','Closed'))                 AS closed_leads,
  ROUND(
    100.0 * COUNT(l.id) FILTER (WHERE l.status IN ('Won','Closed'))
    / NULLIF(COUNT(l.id), 0), 1
  )                                                       AS close_rate_pct,
  SUM(l.budget_max) FILTER (WHERE l.status NOT IN ('Won','Lost','NC','Closed')) AS pipeline_value,
  MAX(la.created_at)                                      AS last_activity_at
FROM workspaces w
JOIN profiles  p  ON p.id = w.owner_id
LEFT JOIN leads l ON l.workspace_id = w.id
LEFT JOIN lead_activities la ON la.workspace_id = w.id
WHERE w.plan = 'agent'
GROUP BY w.id, w.name, p.email, p.role;


-- ─────────────────────────────────────────────────────────────────────────────
-- 19. Security hardening (matches the advisor-clean state of the built DB)
--     • Enable RLS on admin-only tables (service_role bypasses; blocks anon/auth)
--     • shared_calculations: public read (share links), writes via admin
--     • team_pipeline_summary: security_invoker (respects caller RLS)
--     • pin search_path on trigger functions
--     • revoke RPC EXECUTE where not intended
-- ─────────────────────────────────────────────────────────────────────────────
ALTER TABLE import_batches   ENABLE ROW LEVEL SECURITY;
ALTER TABLE mapping_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE brochures        ENABLE ROW LEVEL SECURITY;
ALTER TABLE crm_activities   ENABLE ROW LEVEL SECURITY;

ALTER TABLE shared_calculations ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "sc_public_read" ON shared_calculations;
CREATE POLICY "sc_public_read" ON shared_calculations FOR SELECT USING (true);

ALTER VIEW team_pipeline_summary SET (security_invoker = true);

ALTER FUNCTION public.touch_updated_at() SET search_path = public;
ALTER FUNCTION public.assign_cs_id()     SET search_path = public;

REVOKE EXECUTE ON FUNCTION public.handle_new_user()             FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.accept_workspace_invite(TEXT) FROM anon;
REVOKE EXECUTE ON FUNCTION public.promote_to_team(TEXT)         FROM anon;
REVOKE EXECUTE ON FUNCTION public.get_my_workspace_id()         FROM anon;
REVOKE EXECUTE ON FUNCTION public.get_visible_workspace_ids()   FROM anon;


-- ═══════════════════════════════════════════════════════════════════════════════
-- DONE.  Tables: profiles, leads, lead_activities, lead_tasks, team_members, deals,
--   properties, notifications, routing_rules, import_batches, mapping_profiles,
--   sequences, sequence_steps, sequence_enrollments, shared_calculations,
--   portal_leads, saved_reports, subscriptions, billing_events, brochures,
--   crm_activities, workspaces, workspace_invites.
-- View: team_pipeline_summary.
-- Functions: touch_updated_at, assign_cs_id, handle_new_user, get_my_workspace_id,
--   get_visible_workspace_ids, accept_workspace_invite, promote_to_team.
-- ═══════════════════════════════════════════════════════════════════════════════
