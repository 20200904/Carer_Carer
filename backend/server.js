require('dotenv').config();
const express = require('express');
const http = require('http');
const twilio = require('twilio');
const helmet = require('helmet');
const cors = require('cors');
const rateLimit = require('express-rate-limit');
const { body, validationResult } = require('express-validator');
const multer = require('multer');
const { OpenAI, toFile } = require('openai');
const fs = require('fs');
const os = require('os');

const app = express();

// ─── Security Middleware ──────────────────────────────────────────────────────

app.use(helmet());

const allowedOrigins = (process.env.ALLOWED_ORIGINS || '').split(',').filter(Boolean);
app.use(cors({
  origin: (origin, callback) => {
    if (!origin || allowedOrigins.length === 0 || allowedOrigins.includes(origin)) {
      callback(null, true);
    } else {
      callback(new Error('CORS policy: origin not allowed'));
    }
  },
  methods: ['GET', 'POST'],
  allowedHeaders: ['Content-Type', 'Authorization'],
}));

const generalLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  max: 200,
  standardHeaders: true,
  legacyHeaders: false,
  message: { error: 'Too many requests. Please try again later.' },
});
app.use(generalLimiter);

const callLimiter = rateLimit({ windowMs: 5 * 60 * 1000, max: 5, message: { error: 'Call rate limit exceeded.' } });

app.use(express.json({ limit: '10mb' }));
app.use(express.urlencoded({ extended: true }));

// Multer for audio file uploads (STT)
const upload = multer({
  dest: os.tmpdir(),
  limits: { fileSize: 10 * 1024 * 1024 }, // 10MB max
  fileFilter: (_req, file, cb) => {
    const allowed = ['audio/wav', 'audio/wave', 'audio/x-wav', 'audio/mpeg', 'audio/mp3', 'application/octet-stream'];
    cb(null, allowed.includes(file.mimetype) || file.originalname.endsWith('.wav') || file.originalname.endsWith('.mp3'));
  },
});

const server = http.createServer(app);

// ─── OpenAI Client ───────────────────────────────────────────────────────────

const openai = new OpenAI({
  apiKey: process.env.OPENAI_API_KEY,
});

const CHAT_MODEL = process.env.OPENAI_CHAT_MODEL || 'gpt-4o-mini';
const STT_MODEL = process.env.OPENAI_STT_MODEL || 'whisper-1';
const TTS_MODEL = process.env.OPENAI_TTS_MODEL || 'tts-1';
const TTS_VOICE_DEFAULT = process.env.OPENAI_TTS_VOICE || 'nova';
const VALID_TTS_VOICES = ['alloy', 'echo', 'fable', 'onyx', 'nova', 'shimmer'];

// ─── Twilio Client ───────────────────────────────────────────────────────────

const twilioClient = twilio(
  process.env.TWILIO_ACCOUNT_SID,
  process.env.TWILIO_AUTH_TOKEN
);

// In-memory conversation state keyed by CallSid
const callState = new Map();

// ─── Auth Middleware ──────────────────────────────────────────────────────────

function requireApiAuth(req, res, next) {
  const authHeader = req.headers.authorization;
  const expectedSecret = process.env.API_SECRET;
  if (!expectedSecret) {
    console.error('[AUTH] API_SECRET not configured');
    return res.status(500).json({ error: 'Server misconfigured' });
  }
  if (!authHeader || !authHeader.startsWith('Bearer ') || authHeader.slice(7) !== expectedSecret) {
    return res.status(403).json({ error: 'Forbidden' });
  }
  next();
}

function requireTwilioSignature(req, res, next) {
  const twilioSignature = req.headers['x-twilio-signature'];
  const url = process.env.PUBLIC_URL + req.originalUrl;
  if (!twilioSignature) return res.status(403).json({ error: 'Forbidden' });
  const isValid = twilio.validateRequest(process.env.TWILIO_AUTH_TOKEN, twilioSignature, url, req.body || {});
  if (!isValid) return res.status(403).json({ error: 'Invalid Twilio signature' });
  next();
}

// ─── Validation Helpers ───────────────────────────────────────────────────────

const phoneRegex = /^\+[1-9]\d{7,14}$/;

function handleValidationErrors(req, res, next) {
  const errors = validationResult(req);
  if (!errors.isEmpty()) {
    return res.status(400).json({ error: 'Invalid input', details: errors.array().map(e => e.msg) });
  }
  next();
}

function escapeXml(text) {
  if (!text) return '';
  return text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&apos;');
}

// ─── OpenAI Speech Helpers ────────────────────────────────────────────────────

async function openaiSTT(audioFilePath, originalName = 'audio.wav') {
  const file = await toFile(fs.createReadStream(audioFilePath), originalName);
  const result = await openai.audio.transcriptions.create({
    file,
    model: STT_MODEL,
    language: 'en',
  });
  return result.text || '';
}

async function openaiTTS(text, voice = TTS_VOICE_DEFAULT) {
  const safeVoice = VALID_TTS_VOICES.includes(voice) ? voice : TTS_VOICE_DEFAULT;
  const response = await openai.audio.speech.create({
    model: TTS_MODEL,
    voice: safeVoice,
    input: text,
    response_format: 'mp3',
  });
  return Buffer.from(await response.arrayBuffer());
}

// ─── OpenAI Chat Helper ───────────────────────────────────────────────────────

async function aiChat(messages, maxTokens = 150) {
  const response = await openai.chat.completions.create({
    model: CHAT_MODEL,
    max_tokens: maxTokens,
    messages,
  });
  return response.choices[0].message.content.trim();
}

// ═══════════════════════════════════════════════════════════════════════════════
// API PROXY ENDPOINTS (Flutter app → Backend → OpenAI)
// ═══════════════════════════════════════════════════════════════════════════════

// ─── Health check ─────────────────────────────────────────────────────────────

app.get('/health', (_req, res) => res.json({ status: 'ok' }));

// ─── /api/transcribe — OpenAI Whisper STT ─────────────────────────────────────

app.post('/api/transcribe', requireApiAuth, upload.single('audio'), async (req, res) => {
  if (!req.file) {
    return res.status(400).json({ error: 'No audio file provided' });
  }

  try {
    const text = await openaiSTT(req.file.path, req.file.originalname);
    res.json({ text });
  } catch (err) {
    console.error('[STT] Error:', err.message);
    res.status(500).json({ error: 'Transcription failed' });
  } finally {
    try { fs.unlinkSync(req.file.path); } catch (_) {}
  }
});

// ─── /api/tts — OpenAI TTS ────────────────────────────────────────────────────

app.post(
  '/api/tts',
  requireApiAuth,
  [
    body('text').isString().isLength({ min: 1, max: 5000 }).withMessage('Text required (max 5000 chars)'),
    body('voice').optional().isString().isLength({ max: 100 }),
  ],
  handleValidationErrors,
  async (req, res) => {
    const { text, voice } = req.body;

    try {
      const audioBuffer = await openaiTTS(text, voice);
      res.set({
        'Content-Type': 'audio/mpeg',
        'Content-Length': audioBuffer.length,
      });
      res.send(audioBuffer);
    } catch (err) {
      console.error('[TTS] Error:', err.message);
      res.status(500).json({ error: 'TTS failed' });
    }
  }
);

// ─── /api/chat — OpenAI Chat ──────────────────────────────────────────────────

app.post(
  '/api/chat',
  requireApiAuth,
  [
    body('messages').isArray({ min: 1 }).withMessage('messages array required'),
    body('maxTokens').optional().isInt({ min: 1, max: 2000 }),
  ],
  handleValidationErrors,
  async (req, res) => {
    const { messages, maxTokens } = req.body;

    try {
      const reply = await aiChat(messages, maxTokens || 300);
      res.json({ content: reply });
    } catch (err) {
      console.error('[Chat] Error:', err.message);
      res.status(500).json({ error: 'Chat failed' });
    }
  }
);

// ─── /api/letter — OpenAI Vision (letter explainer) ───────────────────────────

app.post(
  '/api/letter',
  requireApiAuth,
  [
    body('image').isString().isLength({ min: 100 }).withMessage('Base64 image required'),
  ],
  handleValidationErrors,
  async (req, res) => {
    const { image } = req.body;

    const systemPrompt = `You explain official UK government and NHS letters to elderly people.
Return ONLY valid JSON with exactly these four keys:
{"documentType": "...", "meaning": "...", "action": "...", "consequence": "..."}

Rules:
- "documentType": A short plain-English name for this document (e.g. "NHS Appointment Letter"). Maximum 6 words.
- Maximum 40 words per field for meaning, action, and consequence
- Plain British English, no jargon
- "meaning": What this letter is saying in simple terms
- "action": Exactly what the person needs to do and by when
- "consequence": What happens if they do nothing (be specific but calm)
- Never use the word "you may" — be direct and clear`;

    try {
      const response = await openai.chat.completions.create({
        model: CHAT_MODEL,
        max_tokens: 600,
        messages: [
          { role: 'system', content: systemPrompt },
          {
            role: 'user',
            content: [
              { type: 'image_url', image_url: { url: `data:image/jpeg;base64,${image}`, detail: 'high' } },
              { type: 'text', text: 'Please explain this letter.' },
            ],
          },
        ],
      });

      const text = response.choices[0].message.content.trim();
      const cleaned = text.replace(/```json?\s*|\s*```/g, '').trim();
      const parsed = JSON.parse(cleaned);
      res.json(parsed);
    } catch (err) {
      console.error('[Letter] Error:', err.message);
      res.status(500).json({ error: 'Letter explanation failed' });
    }
  }
);

// ═══════════════════════════════════════════════════════════════════════════════
// TWILIO VOICE CALL ENDPOINTS
// ═══════════════════════════════════════════════════════════════════════════════

// ─── Initiate outbound check-in call ──────────────────────────────────────────

app.post(
  '/initiate-call',
  requireApiAuth,
  callLimiter,
  [
    body('to').matches(phoneRegex).withMessage('Invalid phone number (E.164)'),
    body('userId').isString().notEmpty(),
    body('context').optional().isIn(['morning', 'afternoon', 'evening', 'adhoc']),
  ],
  handleValidationErrors,
  async (req, res) => {
    const { to, userId, context } = req.body;
    try {
      const call = await twilioClient.calls.create({
        to,
        from: process.env.TWILIO_PHONE_NUMBER,
        url: `${process.env.PUBLIC_URL}/twiml?userId=${encodeURIComponent(userId)}&context=${encodeURIComponent(context || 'adhoc')}`,
        statusCallback: `${process.env.PUBLIC_URL}/call-status`,
        statusCallbackMethod: 'POST',
      });
      console.log(`[Twilio] Outbound call initiated: ${call.sid}`);
      res.json({ callSid: call.sid });
    } catch (err) {
      console.error('[Twilio] Initiate call error:', err.message);
      res.status(500).json({ error: 'Failed to initiate call' });
    }
  }
);

// ─── TwiML endpoints (Twilio callbacks) ───────────────────────────────────────

app.post('/twiml', requireTwilioSignature, async (req, res) => {
  const { userId, context } = req.query;
  const callSid = req.body.CallSid;
  const validContexts = ['morning', 'afternoon', 'evening', 'adhoc'];
  const safeContext = validContexts.includes(context) ? context : 'adhoc';

  const greeting = await aiChat([
    { role: 'system', content: buildSystemPrompt(safeContext) },
    { role: 'user', content: 'Greet me warmly to start the check-in. Under 20 words.' },
  ]);

  callState.set(callSid, { userId, context: safeContext, history: [{ role: 'assistant', content: greeting }], turnCount: 0 });
  res.type('text/xml').send(buildGatherTwiML(greeting));
});

app.post('/respond', requireTwilioSignature, async (req, res) => {
  const callSid = req.body.CallSid;
  const speechResult = req.body.SpeechResult || '';
  const confidence = parseFloat(req.body.Confidence || '0');

  const state = callState.get(callSid);
  if (!state) {
    return res.type('text/xml').send('<Response><Say>Sorry, something went wrong. Goodbye.</Say><Hangup/></Response>');
  }

  state.turnCount = (state.turnCount || 0) + 1;
  if (state.turnCount > 30) {
    callState.delete(callSid);
    return res.type('text/xml').send('<Response><Say voice="Polly.Amy">We have been chatting for a while. Take care. Goodbye.</Say><Hangup/></Response>');
  }

  if (!speechResult || confidence < 0.3) {
    const reply = await aiChat([
      { role: 'system', content: buildSystemPrompt(state.context) },
      ...state.history,
      { role: 'user', content: 'Gently ask the user to repeat what they said, or ask if they are still there.' },
    ]);
    return res.type('text/xml').send(buildGatherTwiML(reply));
  }

  console.log(`[Call ${callSid}] User speech received (${speechResult.length} chars)`);
  state.history.push({ role: 'user', content: speechResult });

  const reply = await aiChat([
    { role: 'system', content: buildSystemPrompt(state.context) },
    ...state.history,
  ]);
  state.history.push({ role: 'assistant', content: reply });
  console.log(`[Call ${callSid}] Cura response sent (${reply.length} chars)`);
  res.type('text/xml').send(buildGatherTwiML(reply));
});

app.post('/call-status', requireTwilioSignature, (req, res) => {
  const { CallSid, CallStatus } = req.body;
  console.log(`[Twilio] Call ${CallSid} status: ${CallStatus}`);
  if (['completed', 'failed', 'busy', 'no-answer'].includes(CallStatus)) callState.delete(CallSid);
  res.sendStatus(200);
});

// ─── Helpers ──────────────────────────────────────────────────────────────────

function buildGatherTwiML(sayText) {
  const actionUrl = `${process.env.PUBLIC_URL}/respond`;
  return `<?xml version="1.0" encoding="UTF-8"?>
<Response>
  <Gather input="speech" action="${actionUrl}" method="POST" speechTimeout="auto" language="en-GB" enhanced="true">
    <Say voice="Polly.Amy">${escapeXml(sayText)}</Say>
  </Gather>
  <Say voice="Polly.Amy">I didn't catch that. Take care. Goodbye.</Say>
  <Hangup/>
</Response>`;
}

function buildSystemPrompt(context) {
  const today = new Date().toLocaleDateString('en-GB', { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' });
  const contexts = {
    morning: 'MORNING CHECK-IN: Gently assess sleep quality (ask for a score 1-10), any pain, mood.',
    afternoon: 'AFTERNOON CHECK-IN: Check how the day is going, energy levels.',
    evening: 'EVENING CHECK-IN: Review the day. Acknowledge their hard work. Ask if they have rested.',
    adhoc: 'GENERAL CONVERSATION: Be warm and responsive to whatever they need.',
  };
  return `You are Cura, a warm AI companion for unpaid elderly carers in the UK.
SAFETY RULES:
- NEVER diagnose, prescribe, or give medical treatment advice
- If the user describes a medical emergency (chest pain, breathing problems, fallen and can't get up, stroke): tell them to call 999 right now if they can.
- Keep responses under 50 words — this is a phone call
- Warm, simple British English for someone aged 60-80
- Ask only one question at a time
Today is ${today}.
${contexts[context] || contexts.adhoc}`;
}

// ─── Global error handler ─────────────────────────────────────────────────────

app.use((err, _req, res, _next) => {
  console.error('[Server] Unhandled error:', err.message);
  res.status(500).json({ error: 'Internal server error' });
});

// ─── Start server ─────────────────────────────────────────────────────────────

const PORT = process.env.PORT || 3000;
server.listen(PORT, () => console.log(`Cura backend running on port ${PORT}`));
