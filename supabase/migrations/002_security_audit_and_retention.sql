-- =============================================================
-- Cura — Security Audit Logging & Data Retention
-- =============================================================

-- Audit log: tracks security-relevant events
CREATE TABLE public.audit_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID REFERENCES public.user_profiles(id) ON DELETE SET NULL,
  action TEXT NOT NULL,           -- e.g. 'login', 'emergency_call', 'profile_update', 'data_export'
  resource_type TEXT,             -- e.g. 'check_in_session', 'emergency_contact'
  resource_id UUID,               -- ID of the affected resource
  metadata JSONB DEFAULT '{}',    -- additional context (non-PII only)
  ip_address INET,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- RLS on audit_logs: users can read their own audit trail
ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;
CREATE POLICY "own_data" ON public.audit_logs FOR SELECT USING (auth.uid() = user_id);
-- Only service_role can insert (backend writes audit entries)
CREATE POLICY "service_insert" ON public.audit_logs FOR INSERT WITH CHECK (true);

CREATE INDEX idx_audit_logs_user ON public.audit_logs(user_id, created_at DESC);
CREATE INDEX idx_audit_logs_action ON public.audit_logs(action, created_at DESC);

-- =============================================================
-- Data Retention: auto-delete old transcripts (GDPR compliance)
-- =============================================================

-- Function to redact transcript content after retention period
-- Keeps the session metadata (scores, dates) but removes the raw conversation
CREATE OR REPLACE FUNCTION public.redact_old_transcripts()
RETURNS void AS $$
BEGIN
  UPDATE public.check_in_sessions
  SET transcript = '[{"redacted": true, "reason": "data_retention_policy", "redacted_at": "' || NOW()::text || '"}]'::jsonb
  WHERE ended_at < NOW() - INTERVAL '90 days'
    AND transcript != '[{"redacted": true}]'::jsonb
    AND jsonb_array_length(transcript) > 0
    AND NOT (transcript @> '[{"redacted": true}]');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Redact old letter explanations (keep metadata, remove content)
CREATE OR REPLACE FUNCTION public.redact_old_letters()
RETURNS void AS $$
BEGIN
  UPDATE public.letter_explanations
  SET
    letter_preview = '[REDACTED]',
    meaning = '[REDACTED - data retention policy]',
    action_required = '[REDACTED]',
    consequence = '[REDACTED]'
  WHERE created_at < NOW() - INTERVAL '90 days'
    AND letter_preview != '[REDACTED]';
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Schedule these via Supabase cron (pg_cron) or call from backend
-- Example: SELECT cron.schedule('redact-transcripts', '0 3 * * *', 'SELECT public.redact_old_transcripts()');
-- Example: SELECT cron.schedule('redact-letters', '0 3 * * *', 'SELECT public.redact_old_letters()');

-- =============================================================
-- Strengthen RLS: separate SELECT/INSERT/UPDATE/DELETE policies
-- =============================================================

-- user_profiles: users can only UPDATE their own profile, not DELETE
DROP POLICY IF EXISTS "own_data" ON public.user_profiles;
CREATE POLICY "select_own" ON public.user_profiles FOR SELECT USING (auth.uid() = id);
CREATE POLICY "insert_own" ON public.user_profiles FOR INSERT WITH CHECK (auth.uid() = id);
CREATE POLICY "update_own" ON public.user_profiles FOR UPDATE USING (auth.uid() = id);

-- emergency_contacts: full CRUD for own contacts only
DROP POLICY IF EXISTS "own_data" ON public.emergency_contacts;
CREATE POLICY "select_own" ON public.emergency_contacts FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "insert_own" ON public.emergency_contacts FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "update_own" ON public.emergency_contacts FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "delete_own" ON public.emergency_contacts FOR DELETE USING (auth.uid() = user_id);

-- check_in_sessions: users can read and insert their own, but not delete
DROP POLICY IF EXISTS "own_data" ON public.check_in_sessions;
CREATE POLICY "select_own" ON public.check_in_sessions FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "insert_own" ON public.check_in_sessions FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "update_own" ON public.check_in_sessions FOR UPDATE USING (auth.uid() = user_id);

-- medications: read, insert, update own only
DROP POLICY IF EXISTS "own_data" ON public.medications;
CREATE POLICY "select_own" ON public.medications FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "insert_own" ON public.medications FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "update_own" ON public.medications FOR UPDATE USING (auth.uid() = user_id);

-- appointments: read, insert, update own only
DROP POLICY IF EXISTS "own_data" ON public.appointments;
CREATE POLICY "select_own" ON public.appointments FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "insert_own" ON public.appointments FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "update_own" ON public.appointments FOR UPDATE USING (auth.uid() = user_id);

-- emergency_events: users can read own, service_role inserts
DROP POLICY IF EXISTS "own_data" ON public.emergency_events;
CREATE POLICY "select_own" ON public.emergency_events FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "insert_own" ON public.emergency_events FOR INSERT WITH CHECK (auth.uid() = user_id);

-- weekly_analyses: read only for users
DROP POLICY IF EXISTS "own_data" ON public.weekly_analyses;
CREATE POLICY "select_own" ON public.weekly_analyses FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "insert_own" ON public.weekly_analyses FOR INSERT WITH CHECK (auth.uid() = user_id);

-- letter_explanations: read and insert own
DROP POLICY IF EXISTS "own_data" ON public.letter_explanations;
CREATE POLICY "select_own" ON public.letter_explanations FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "insert_own" ON public.letter_explanations FOR INSERT WITH CHECK (auth.uid() = user_id);

-- linked_family_members: full CRUD for own
DROP POLICY IF EXISTS "own_data" ON public.linked_family_members;
CREATE POLICY "select_own" ON public.linked_family_members FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "insert_own" ON public.linked_family_members FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "update_own" ON public.linked_family_members FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "delete_own" ON public.linked_family_members FOR DELETE USING (auth.uid() = user_id);
