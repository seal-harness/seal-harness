/**
 * The example content the design's screens show, as the gateway would send
 * it. Only example data: no real people, keys or addresses.
 */
import type { Api, Stream } from './serve.ts'

/** The moment every scene is drawn at. The design's times are read against it. */
export const NOW = '2026-11-30T14:17:00Z'

const at = (hhmm: string, day = '2026-11-30') => `${day}T${hhmm}:00Z`

function session(id: string, title: string, lastActive: string, extra: Record<string, unknown> = {}) {
  return {
    id, agent: 'seal-coder', model: 'gemma4:31b', runtime: 'local', channel: null, channelUserId: null,
    repoUrl: 'https://github.com/seal-harness/seal-harness.git', description: title, autoSummary: null,
    firstMessageSnippet: null, createdAt: lastActive, lastActive, tokensUsed: null, ...extra,
  }
}

/** The design's session list: two waiting for an answer, one working, one failed, the rest idle, four archived. */
export const LISTS = {
  tabSessions: [],
  recentSessions: [
    session('s-cache', 'Cache provider model list', at('14:15')),
    session('s-utf8', 'Fix transcript writer UTF-8', at('14:12')),
    session('s-allow', 'Browser allow-list design', at('13:17')),
    session('s-nightly', 'Nightly dependency check', at('03:00'), { repoUrl: null }),
    session('s-telegram', 'Telegram pairing flow', at('12:10'), { channel: 'telegram', channelUserId: 'Mara', repoUrl: null }),
    session('s-cron', 'Cron predicate tests', at('11:05')),
    session('s-openrouter', 'OpenRouter provider setup', at('09:12'), { repoUrl: null }),
  ],
  archivedSessions: [
    session('s-a1', 'Release notes for 0.4', at('10:00', '2026-11-27')),
    session('s-a2', 'Vault key rotation', at('10:00', '2026-11-26')),
    session('s-a3', 'Signal channel spike', at('10:00', '2026-11-25')),
    session('s-a4', 'Tidy the Makefile', at('10:00', '2026-11-24')),
  ],
  thinkingSessionIds: ['s-allow'],
  needsYouSessionIds: ['s-cache', 's-utf8'],
  failedSessionIds: ['s-nightly'],
}

export const NO_SESSIONS = { tabSessions: [], recentSessions: [], archivedSessions: [], thinkingSessionIds: [], needsYouSessionIds: [] }

export const SIGNED_IN = { state: 'open', authenticated: true, origin: null, rp_id: null, usable_credentials: 0, enrollment_via: 'none' }
export const SETUP_DONE = { required_complete: true, steps: [], providers: [] }

/** What every signed-in app screen asks for. */
/** Every check fine, as the design's top bar shows it ("All systems ready"). */
export const HEALTH_OK = {
  overall: 'ok',
  reasons: [],
  checks: ['access', 'vault', 'provider', 'schedules', 'channels'].map((id) => ({ id, status: 'ok', code: `${id}_ok`, checkedAt: at('09:00'), data: {} })),
}

const LIMITS = { maxUnsentMbPerSession: 200, maxFileMb: 20, maxFilesPerMessage: 10 }
const ATTACHMENT_LIMITS = {
  ...LIMITS,
  defaults: LIMITS,
  bounds: { maxUnsentMbPerSession: { min: 1, max: 2048 }, maxFileMb: { min: 1, max: 200 }, maxFilesPerMessage: { min: 1, max: 50 } },
}

export function appApi(lists: unknown = LISTS): Api {
  return { 'GET /api/auth/status': SIGNED_IN, 'GET /api/setup': SETUP_DONE, 'GET /api/lists': lists, 'GET /api/health/checks': HEALTH_OK, 'GET /api/settings/attachments': ATTACHMENT_LIMITS }
}

export const HELLO = { type: 'hello', serverStartedAt: at('09:00') }

/** The stream of a signed-in app: hello, then nothing until a session is focused. */
export const quietStream: Stream = { open: [HELLO] }

// ---------- one session, waiting for an answer ----------

const CACHE_REQUEST = {
  id: 'e-1', timestamp: at('14:02'), direction: 'request', harness: 'seal-coder', model: 'gemma4:31b',
  convLen: 1, channel: null, userId: null, internal: null, raw: '',
  payload: {
    messages: [{ role: 'user', content: [{ type: 'text', text: 'Cache the provider model catalogue so the picker does not refetch on every click. Tests first.' }] }],
  },
}

const CACHE_REPLY_TEXT = [
  '**Failures are deliberately not cached.** Memoising an absence of evidence would pin a short outage in place for the whole lifetime of the cache, so a recovered endpoint would still read as broken. There is a test asserting exactly that.',
  '**Tests first, as promised**',
  '- 5 new cache cases written first, **11 of 11 failed** against the missing export\n- Implemented, then 11 of 11 pass',
  'One thing you should know: the first full `make check` failed on a flaky test that was already there.',
].join('\n\n')

const CACHE_REPLY = {
  id: 'e-2', timestamp: at('14:09'), direction: 'response', harness: 'seal-coder', model: 'gemma4:31b',
  convLen: 2, channel: null, userId: null, internal: null, raw: '',
  payload: { content: [{ type: 'text', text: CACHE_REPLY_TEXT }], usage: { input_tokens: 17_900, output_tokens: 500 } },
}

const CACHE_ASK = {
  id: 'q-1', kind: 'ask_human', question: 'Do you want me to update the pull request description with the flaky test?',
  options: [{ label: 'Yes, update it', description: null }, { label: 'No, leave it', description: null }],
}

export const cacheSession: { api: Api; stream: Stream } = {
  api: {
    ...appApi(),
    'GET /api/sessions/s-cache/transcript?limit=50': [CACHE_REQUEST, CACHE_REPLY],
    // the question holds the turn open: Seal reports the turn as running
    'GET /api/sessions/s-cache/state': { turn: { turnId: 't-1', state: 'running' }, questions: [CACHE_ASK] },
    'GET /api/sessions/s-cache/questions': [CACHE_ASK],
  },
  stream: {
    open: [HELLO],
    focus: (id) => [{ type: 'replay-end', sessionId: id, lastReplayedEntryId: id === 's-cache' ? 'e-2' : null }],
  },
}

// ---------- one session, its last turn failed ----------

const NIGHTLY_REQUEST = {
  id: 'n-1', timestamp: at('03:00'), direction: 'request', harness: 'seal-coder', model: 'gemma4:31b',
  convLen: 1, channel: null, userId: null, internal: null, raw: '',
  payload: { messages: [{ role: 'user', content: [{ type: 'text', text: 'Check the dependency list for newer releases and report. Do not update anything.' }] }] },
}

const NIGHTLY_REPLY = {
  id: 'n-2', timestamp: at('03:02'), direction: 'response', harness: 'seal-coder', model: 'gemma4:31b',
  convLen: 2, channel: null, userId: null, internal: null, raw: '',
  payload: { content: [{ type: 'text', text: 'I have compared 31 of 46 packages so far. Four have a newer release.' }], usage: { input_tokens: 6_000, output_tokens: 200 } },
}

const NIGHTLY_FAILURE = {
  id: 'h-n3', timestamp: at('03:02'), direction: 'request', harness: null, model: null,
  convLen: null, channel: null, userId: null, internal: null, raw: '',
  payload: { failure: { headline: 'the provider refused the request: too many requests', cause: 'rate-limited', ref: 'r-n3' } },
}

export const failedSession: { api: Api; stream: Stream } = {
  api: {
    ...appApi(),
    'GET /api/sessions/s-nightly/transcript?limit=50': [NIGHTLY_REQUEST, NIGHTLY_REPLY, NIGHTLY_FAILURE],
    'GET /api/sessions/s-nightly/state': { turn: null, questions: [] },
    'GET /api/sessions/s-nightly/questions': [],
  },
  stream: {
    open: [HELLO],
    focus: (id) => [{ type: 'replay-end', sessionId: id, lastReplayedEntryId: id === 's-nightly' ? 'h-n3' : null }],
  },
}

/** A fork of the waiting session at its reply, not started yet: the whole transcript is loaded to copy from. */
export const forkDraft: { api: Api; stream: Stream } = {
  api: { ...appApi(), 'GET /api/sessions/s-cache/transcript': [CACHE_REQUEST, CACHE_REPLY] },
  stream: quietStream,
}

// ---------- settings: skills ----------

const skill = (id: string, description: string, group: string | null, body = '') =>
  ({ id, description, group, body, updated_at: at('13:40') })

const COMMIT_MESSAGE_BODY = [
  '# Commit message',
  '',
  'Write the subject in the imperative, under 60 characters.',
  'Leave one blank line, then say why the change was needed.',
  '',
  '- One logical change per commit.',
  '- Mention the issue number when there is one.',
  '- Never skip the checks that run before a commit.',
].join('\n')

export const SKILLS = [
  skill('user/commit-message', "Write commit messages in this project's style", null, COMMIT_MESSAGE_BODY),
  skill('user/test-first', 'Failing test, then the smallest change', null),
  skill('user/haskell-style', 'Import, naming and record conventions', null),
  skill('user/release/changelog-entry', 'Add one changelog line per merged change', 'release'),
  skill('user/release/release-checklist', 'Steps to run before tagging a release', 'release'),
]

// ---------- automation: schedules ----------

export const AGENTS = [
  { id: 'seal-coder', displayName: 'seal-coder', provider: 'ollama', model: 'gemma4:31b', system: null, tools: 'all', group: null, isDefault: true },
]

const NIGHTLY = {
  id: 'n1', name: 'nightly', schedule: '0 3 * * *', timezone: 'Europe/Berlin',
  prompt: 'Check the dependencies of seal-harness for new releases and security advisories. Summarise what changed and what needs a decision from me.',
  agent_def_id: 'seal-coder', enabled: true, last_fire: '2026-11-30T02:00:00Z', run_count: 41, consecutive_failures: 2,
}

export const SCHEDULES = [
  NIGHTLY,
  { id: 'w1', name: 'weekly-report', schedule: '0 8 * * 1', timezone: 'Europe/Berlin', prompt: 'Write the weekly report.', agent_def_id: 'seal-coder', enabled: true, last_fire: '2026-11-30T07:00:00Z', run_count: 12, consecutive_failures: 0 },
  { id: 'r1', name: 'release-notes-draft', schedule: '0 9 1 * *', timezone: 'Europe/Berlin', prompt: 'Draft the release notes.', agent_def_id: 'seal-coder', enabled: false, last_fire: null, run_count: 0, consecutive_failures: 0 },
]

export const NIGHTLY_WITH_NEXT = { ...NIGHTLY, next_fire: '2026-12-01T02:00:00Z' }

/** The stream of a server that offers the schedule routes. */
export const scheduleStream: Stream = { open: [{ ...HELLO, features: ['schedule-runs', 'schedule-preview', 'schedule-run'] }] }

const nightlyRun = (day: string, took: number, status: 'completed' | 'failed', sessionId: string) => {
  const startedAt = `${day}T02:00:00Z`
  return { startedAt, endedAt: new Date(Date.parse(startedAt) + took * 1000).toISOString(), status, sessionId, manual: false }
}

/** Seal's next three runs of nightly, from the scenes' now. */
export const NIGHTLY_PREVIEW = { valid: true, nextRuns: ['2026-12-01T02:00:00Z', '2026-12-02T02:00:00Z', '2026-12-03T02:00:00Z'] }

/** The design's six newest runs of nightly; the two newest failed. */
export const NIGHTLY_RUNS = {
  runs: [
    nightlyRun('2026-11-30', 108, 'failed', 's-nightly-6'),
    nightlyRun('2026-11-29', 5, 'failed', 's-nightly-5'),
    nightlyRun('2026-11-28', 372, 'completed', 's-nightly-4'),
    nightlyRun('2026-11-27', 288, 'completed', 's-nightly-3'),
    nightlyRun('2026-11-26', 423, 'completed', 's-nightly-2'),
    nightlyRun('2026-11-25', 331, 'completed', 's-nightly-1'),
  ],
}

// ---------- setup: sign in ----------

export const SIGN_IN_NEEDED = {
  state: 'passkey', authenticated: false, origin: 'https://seal.example.dev', rp_id: 'seal.example.dev',
  usable_credentials: 1, enrollment_via: 'none',
}

/** The configured provider and its model, as the design's examples name them. */
export const PROVIDERS = [
  { name: 'ollama', type: 'ollama', configured: true, isDefault: true, defaultModel: 'gemma4:31b', models: ['gemma4:31b'], baseUrl: null, authStatus: 'keyless', requiresBaseUrl: false, requiresName: false, readiness: 'ready', readinessModels: 1 },
]

// ---------- setup ----------

/** Signed in with a passkey, as during first-run setup after step 1. */
export const PASSKEY_SIGNED_IN = {
  state: 'passkey', authenticated: true, origin: 'https://seal.example.dev', rp_id: 'seal.example.dev',
  usable_credentials: 1, enrollment_via: 'none',
}

const card = (id: string, label: string, extra: Record<string, unknown> = {}) => ({
  id, label, configured: false, isDefault: false, default_model: null, models: [],
  requires_base_url: id === 'openai-compatible', requires_name: id === 'openai-compatible', ...extra,
})

function setupCards(cloudSaved: boolean) {
  return [
    card('anthropic', 'Anthropic'),
    card('ollama', 'Ollama', { readiness: 'ready', readiness_models: 2 }),
    card('ollama-cloud', 'Ollama Cloud', { isDefault: true, configured: cloudSaved, default_model: 'gemma4:31b' }),
    card('openrouter', 'OpenRouter'),
    card('openai', 'OpenAI'),
    card('openai-compatible', 'OpenAI-compatible'),
  ]
}

const NO_VAULT = { id: 'vault', required: true, status: 'pending', code: 'no_vault', detail: 'Create an encrypted vault for API keys and tokens.', actions: ['create'] }
const VAULT_NOT_OPEN = { id: 'vault', required: true, status: 'blocked', code: 'vault_not_open', detail: 'The vault is configured but not open in this process.', actions: ['reopen'] }
const VAULT_OPEN = { id: 'vault', required: true, status: 'ready', code: 'vault_open', detail: 'Key type: `x25519`.', actions: [] }
const NO_PROVIDER = { id: 'provider', required: true, status: 'pending', code: 'provider_needs_key', detail: 'Add credentials for ollama-cloud.', actions: ['configure'] }
const PROVIDER_READY = { id: 'provider', required: true, status: 'ready', code: 'provider_ready', detail: 'ollama-cloud · gemma4:31b', actions: [] }

const setupState = (vault: unknown, provider: unknown, cloudSaved = false) => ({
  required_complete: vault === VAULT_OPEN && provider === PROVIDER_READY, steps: [vault, provider], providers: setupCards(cloudSaved),
})

/** Step 2, with creating (or reopening) the vault answered by `failure`. */
export function vaultFails(failure: { status: number; body: unknown }, notOpen = false): Api {
  return {
    'GET /api/auth/status': PASSKEY_SIGNED_IN,
    'GET /api/setup': setupState(notOpen ? VAULT_NOT_OPEN : NO_VAULT, NO_PROVIDER),
    [notOpen ? 'POST /api/setup/vault/reopen' : 'POST /api/setup/vault']: failure,
  }
}

/** Step 4 for Ollama Cloud: saving the key is answered by `save`, the test by `test`. */
export function connectAnswers(save: { status: number; body: unknown }, test: unknown): Api {
  let saved = false
  let refused = false
  return {
    'GET /api/auth/status': PASSKEY_SIGNED_IN,
    'GET /api/setup': () => saved ? setupState(VAULT_OPEN, PROVIDER_READY, true) : setupState(refused ? VAULT_NOT_OPEN : VAULT_OPEN, NO_PROVIDER),
    'POST /api/providers': () => {
      saved = save.status < 400
      refused = !saved
      return save
    },
    'PUT /api/providers/default': {},
    'POST /api/providers/ollama-cloud/test': test,
  }
}
