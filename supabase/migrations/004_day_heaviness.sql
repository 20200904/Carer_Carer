-- =============================================================
-- Kera — Carer self-reported day heaviness (1–10)
-- =============================================================
-- Adds `day_heaviness` to check_in_sessions. The evening check-in asks the
-- carer how heavy the day actually felt on a 1–10 scale; this is treated as
-- ground-truth and blended into the daily burden score (services/
-- burden_service.dart) to override the planned-load signal from calendar +
-- appointment density.
--
-- Nullable on purpose: morning/afternoon check-ins won't set it, and the
-- carer can decline to answer.

ALTER TABLE public.check_in_sessions
  ADD COLUMN IF NOT EXISTS day_heaviness SMALLINT
    CHECK (day_heaviness IS NULL OR (day_heaviness BETWEEN 1 AND 10));
