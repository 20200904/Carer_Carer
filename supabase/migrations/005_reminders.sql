-- =============================================================
-- Kera — Reminders (medication, appointment, task, self-care)
-- =============================================================
-- Reminders are scheduled by the carer during a conversation with Kera, after
-- explicit on-screen confirmation (services/alarm_intent_extractor.dart →
-- features/conversation/widgets/reminder_confirmation_card.dart). This table
-- is the durable record so the reminders survive reinstall and can be listed
-- and cancelled from Profile → Reminders.
--
-- The actual ringing is done by `flutter_local_notifications.zonedSchedule`
-- using `notification_id` as the OS-level handle, so cancelling a row also
-- cancels the scheduled notification.
--
-- Privacy notes:
--  - `label` is the carer's own words. We do not summarise or sanitise it —
--    the reminder's value is precision ("Jim's blood pressure pills" beats
--    "evening medication"). Lock-screen visibility is the carer's own OS
--    setting to make.
--  - Row Level Security is the same `auth.uid() = user_id` policy used
--    everywhere else in the schema.

CREATE TABLE public.reminders (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES public.user_profiles(id) ON DELETE CASCADE,
  kind TEXT NOT NULL
    CHECK (kind IN ('medication', 'appointment', 'task', 'self_care', 'other')),
  label TEXT NOT NULL CHECK (length(label) BETWEEN 1 AND 80),
  hour SMALLINT NOT NULL CHECK (hour BETWEEN 0 AND 23),
  minute SMALLINT NOT NULL CHECK (minute BETWEEN 0 AND 59),
  date DATE,                         -- nullable; required only for 'once'
  recurrence TEXT NOT NULL
    CHECK (recurrence IN ('once', 'daily', 'weekdays', 'weekends', 'weekly')),
  notification_id INTEGER NOT NULL,  -- OS handle for flutter_local_notifications
  source_session_id UUID REFERENCES public.check_in_sessions(id) ON DELETE SET NULL,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT once_requires_date
    CHECK (recurrence <> 'once' OR date IS NOT NULL)
);

ALTER TABLE public.reminders ENABLE ROW LEVEL SECURITY;
CREATE POLICY "own_data" ON public.reminders FOR ALL USING (auth.uid() = user_id);

CREATE INDEX idx_reminders_user_active
  ON public.reminders(user_id, is_active);
