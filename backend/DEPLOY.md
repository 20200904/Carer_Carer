# Backend Deploy

This backend is required for Twilio calling and media-stream handling. Supabase
does not replace it on its own because this service:

- initiates Twilio calls with secret credentials
- serves TwiML webhooks
- receives Twilio status callbacks
- handles the live WebSocket media stream

## Recommended host

Render is the simplest option for this repo because the checked-in
[`render.yaml`](../../render.yaml) can create the
service directly from GitHub.

## Deploy steps

1. Push this repo to GitHub.
2. In Render, choose `New +` -> `Blueprint`.
3. Select the repo and approve the `render.yaml`.
4. Set these environment variables in Render:
   - `PUBLIC_URL` — full Render URL (e.g. `https://cura-backend.onrender.com`)
   - `TWILIO_ACCOUNT_SID`
   - `TWILIO_AUTH_TOKEN`
   - `TWILIO_PHONE_NUMBER`
   - `AZURE_OPENAI_KEY`
   - `AZURE_OPENAI_ENDPOINT`
   - `AZURE_OPENAI_DEPLOYMENT`
   - `AZURE_OPENAI_API_VERSION` (defaults to `2024-10-21`)
   - `AZURE_SPEECH_KEY`
   - `AZURE_SPEECH_REGION`
   - `SUPABASE_URL`
   - `SUPABASE_SERVICE_KEY`
   - `API_SECRET` — shared secret (must match Flutter app `.env`)
   - `ALLOWED_ORIGINS` — comma-separated CORS origins (leave empty for mobile-only)
5. Deploy.

## App update after deploy

Once Render gives you a URL like:

```text
https://cura-backend.onrender.com
```

set the Flutter app backend URL to that value:

- in `cura/.env`, set `BACKEND_URL=https://cura-backend.onrender.com`
- or in the in-app debug field on the schedule screen, paste that URL

## Webhooks

Your backend uses `PUBLIC_URL` for these Twilio callbacks:

- `/twiml`
- `/call-status`
- `/stream` (via `wss://`)

Set `PUBLIC_URL` to the full Render URL so Twilio can reach the service.
