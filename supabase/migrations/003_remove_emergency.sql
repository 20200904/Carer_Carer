-- =============================================================
-- Cura — Remove Emergency Escalation Feature
-- =============================================================
-- Drops the emergency_contacts and emergency_events tables and the
-- check_in_sessions.crisis_flagged column. CASCADE removes dependent
-- RLS policies and the idx_emergency_events_user index.

DROP TABLE IF EXISTS public.emergency_events CASCADE;
DROP TABLE IF EXISTS public.emergency_contacts CASCADE;

ALTER TABLE public.check_in_sessions DROP COLUMN IF EXISTS crisis_flagged;
