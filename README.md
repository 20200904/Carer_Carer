# Cura

**AI voice-first companion for unpaid elderly carers in the UK.**

Cura is a mobile app that provides daily voice check-ins, health tracking, letter explanation, and emergency escalation for unpaid carers looking after elderly loved ones. It uses natural conversation to monitor wellbeing, extract health data, and connect carers with help when they need it most.

Built with Flutter (mobile) + Node.js (backend) + Supabase (database) + Azure AI services.

---

## Customer Journey

![Customer Journey](assets/images/customer_journey.png)

**Morning Check-ins** — Cura calls or the carer taps the voice orb. "Hello, how was your sleep?" It tracks sleep score, pain assessment, and mood.

**Afternoon Task Management & Letter Help** — Cura organises the day by voicing the 3 most important tasks: hospital appointments, medication refills, DWP letter deadlines. Includes a letter explainer and calendar sync.

**Evening Physical Relief & Wind-Down** — Cura checks in one last time. If the carer reported back pain or stiffness earlier, it suggests a pre-vetted 60-120 second audio stretch routine. Includes stretch routines, emotional support, and day summary.

**Anytime Emergency Escalation** — At any point, if Cura detects crisis keywords or the carer triggers a manual alert, the 3-tier emergency system activates.

---

## Features

### Voice Check-ins
- Natural voice conversations via an animated orb interface
- Context-aware: morning (sleep/pain/mood), afternoon (energy/tasks), evening (rest/reflection)
- AI extracts structured health data from conversation (medications, appointments, scores)
- Available as in-app voice or automated Twilio phone calls

### Letter Explainer
- Photograph official UK letters (NHS, DWP, council)
- AI vision explains the document in plain British English
- Returns: what it means, what to do, what happens if you don't

### Health History
- 7-day charts for sleep, pain, and mood scores
- Session transcripts with extracted data
- Crisis event log

### Emergency Escalation (3-tier)
1. **Level 1** — In-app 10-second countdown: "Are you okay?"
2. **Level 2** — Automatic phone call to primary emergency contact via Twilio
3. **Level 3** — Prompt to dial 999 directly

### Profile & Scheduling
- Up to 3 emergency contacts with priority ordering
- Configurable morning/afternoon/evening call times
- GP details storage
- Voice preference selection (4 British English voices)
- Native calendar integration (iOS EventKit / Android Calendar)

---

## Tech Stack

| Layer | Technology |
|-------|-----------|
| Mobile | Flutter (Dart SDK ^3.11.1) |
| State | Riverpod |
| Navigation | GoRouter (3-tab shell with nested routes) |
| Backend | Node.js + Express |
| Database | Supabase (PostgreSQL + Row-Level Security) |
| AI Chat | Azure OpenAI (GPT-4o-mini) |
| Speech | Azure Cognitive Services (STT + TTS, en-GB) |
| Vision | Azure OpenAI Vision (letter analysis) |
| Telephony | Twilio (outbound voice calls + webhooks) |
| Deployment | Render (via `render.yaml` blueprint) |

---

## Architecture

```
cura/
├── lib/
│   ├── core/
│   │   ├── constants/       # App config, crisis keywords
│   │   ├── di/              # Riverpod providers (DI container)
│   │   ├── routing/         # GoRouter with 3-tab navigation
│   │   └── theme/           # Colours, typography, glassmorphic surfaces
│   ├── features/
│   │   ├── home/            # Voice orb, greeting screen
│   │   ├── conversation/    # Active session, summary, conversation provider
│   │   ├── letter_explainer/# Camera capture, result display
│   │   ├── history/         # Charts, session detail
│   │   └── profile/         # Profile, emergency contacts, call schedule
│   ├── models/              # UserProfile, CheckInSession, Medication, etc.
│   ├── services/            # AI, Speech, Supabase, Twilio, Calendar, Emergency
│   └── main.dart
├── backend/
│   ├── server.js            # Express API (Azure proxy + Twilio webhooks)
│   ├── package.json
│   └── DEPLOY.md
├── supabase/
│   └── migrations/          # Schema + RLS policies + audit logging
└── render.yaml              # Render deployment blueprint
```

**Security model:** All AI and telephony credentials are backend-only. The Flutter app communicates exclusively through an authenticated proxy using a shared `API_SECRET` Bearer token. No API keys are stored on-device. Health data is encrypted locally via `flutter_secure_storage`.

---

## Backend Endpoints

| Method | Route | Auth | Description |
|--------|-------|------|-------------|
| GET | `/health` | None | Health check |
| POST | `/api/chat` | Bearer | Azure OpenAI chat proxy |
| POST | `/api/transcribe` | Bearer | Azure Speech STT (audio upload) |
| POST | `/api/tts` | Bearer | Azure Speech TTS (returns MP3) |
| POST | `/api/letter` | Bearer | Letter image analysis (base64 -> JSON) |
| POST | `/initiate-call` | Bearer | Start Twilio check-in call |
| POST | `/emergency-call` | Bearer | Call emergency contact |
| POST | `/twiml` | Twilio sig | TwiML webhook (call greeting) |
| POST | `/respond` | Twilio sig | Speech processing webhook |
| POST | `/call-status` | Twilio sig | Call status callback |

Rate limits: 200 req/15min general, 5 calls/5min, 3 emergency calls/5min.

---

## Database

Supabase PostgreSQL with Row-Level Security on all tables:

- **user_profiles** — Name, mobile, GP info, call schedule preferences
- **emergency_contacts** — Up to 3, priority-ordered
- **check_in_sessions** — Transcripts, health scores, crisis flags, duration
- **medications** — Extracted from conversations (name, dosage, frequency)
- **appointments** — Extracted from conversations, synced to device calendar
- **emergency_events** — Escalation audit trail (level reached, actions taken)
- **weekly_analyses** — AI-generated weekly summaries
- **letter_explanations** — Stored letter analysis results
- **audit_logs** — Login, emergency calls, profile changes

Data redaction: transcripts and letter explanations are automatically masked after 90 days for GDPR compliance.

---

## Getting Started

### Prerequisites

- Flutter SDK (Dart ^3.11.1)
- Node.js 20+
- A Supabase project
- Azure OpenAI + Azure Speech resources (UK South recommended)
- Twilio account with a phone number

### Flutter App

```bash
cd cura/
cp .env.example .env
# Fill in: SUPABASE_URL, SUPABASE_ANON_KEY, BACKEND_URL, API_SECRET
flutter pub get
flutter run
```

### Backend

```bash
cd cura/backend/
cp .env.example .env
# Fill in all Azure, Twilio, Supabase, and security variables
npm install
npm run dev
```

### Database

Run the migrations in your Supabase SQL editor:
1. `supabase/migrations/001_initial_schema.sql`
2. `supabase/migrations/002_security_audit_and_retention.sql`

### Deploy to Production

See [`backend/DEPLOY.md`](backend/DEPLOY.md) for Render deployment instructions. The included `render.yaml` blueprint automates service creation.

---

## Environment Variables

### Flutter App (`.env`)

| Variable | Description |
|----------|-------------|
| `SUPABASE_URL` | Supabase project URL |
| `SUPABASE_ANON_KEY` | Supabase anonymous key |
| `BACKEND_URL` | Node.js backend URL |
| `API_SECRET` | Shared auth secret (must match backend) |

### Backend (`.env`)

| Variable | Description |
|----------|-------------|
| `TWILIO_ACCOUNT_SID` | Twilio account SID |
| `TWILIO_AUTH_TOKEN` | Twilio auth token |
| `TWILIO_PHONE_NUMBER` | Twilio phone number (E.164) |
| `AZURE_OPENAI_KEY` | Azure OpenAI API key |
| `AZURE_OPENAI_ENDPOINT` | Azure OpenAI endpoint URL |
| `AZURE_OPENAI_DEPLOYMENT` | Azure OpenAI deployment name |
| `AZURE_OPENAI_API_VERSION` | API version (default: `2024-10-21`) |
| `AZURE_SPEECH_KEY` | Azure Speech Services key |
| `AZURE_SPEECH_REGION` | Azure Speech region (e.g. `uksouth`) |
| `SUPABASE_URL` | Supabase project URL |
| `SUPABASE_SERVICE_KEY` | Supabase service role key |
| `PUBLIC_URL` | Full backend URL (for Twilio webhooks) |
| `API_SECRET` | Shared auth secret (must match Flutter app) |
| `ALLOWED_ORIGINS` | CORS origins (empty for mobile-only) |

Generate a shared secret:
```bash
node -e "console.log(require('crypto').randomBytes(32).toString('hex'))"
```

---

## Security

- All API keys are backend-only — no credentials on-device
- Row-Level Security on every Supabase table
- Bearer token authentication on all app-to-backend requests
- Twilio HMAC signature validation on all webhook endpoints
- Encrypted local storage for health/PII data (Keychain on iOS, EncryptedSharedPreferences on Android)
- Helmet security headers + CORS whitelist
- Rate limiting on all endpoints
- Input validation (E.164 phone, text length, JSON structure)
- 90-day automatic data redaction for GDPR compliance
- Audit logging for sensitive actions

---

## License

See [LICENSE](LICENSE) for details.
