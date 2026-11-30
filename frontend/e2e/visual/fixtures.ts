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

/** The design's session list: two waiting for an answer, one working, the rest idle, four archived. */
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
}

export const NO_SESSIONS = { tabSessions: [], recentSessions: [], archivedSessions: [], thinkingSessionIds: [], needsYouSessionIds: [] }

export const SIGNED_IN = { state: 'open', authenticated: true, origin: null, rp_id: null, usable_credentials: 0, enrollment_via: 'none' }
export const SETUP_DONE = { required_complete: true, steps: [], providers: [] }

/** What every signed-in app screen asks for. */
export function appApi(lists: unknown = LISTS): Api {
  return { 'GET /api/auth/status': SIGNED_IN, 'GET /api/setup': SETUP_DONE, 'GET /api/lists': lists }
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
