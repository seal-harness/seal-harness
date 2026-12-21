import type { BuildInfo } from '../api/version'
import { causeSentence, knownCause } from './causes'

/** A report for the maintainers: the rows the dialog shows, the text Copy writes, and what is left out. */
export type Report = { rows: [string, string][]; text: string; leftOut: string }

const COMMIT = /^[0-9a-f]{7,40}$/
/** Seal's version and system as the build writes them: "0.9.2", "linux-x86_64". */
const VERSION = /^\d+(\.\d+){0,5}$/
const SYSTEM = /^[a-z0-9]+-[a-z0-9_]+$/

const two = (n: number) => String(n).padStart(2, '0')

export function utc(iso: string): string | null {
  const ms = Date.parse(iso)
  if (Number.isNaN(ms)) return null
  const d = new Date(ms)
  return `${d.getUTCFullYear()}-${two(d.getUTCMonth() + 1)}-${two(d.getUTCDate())} ${two(d.getUTCHours())}:${two(d.getUTCMinutes())}:${two(d.getUTCSeconds())} UTC`
}

export function versionText(b: BuildInfo | null): string | null {
  if (!b || !VERSION.test(b.version)) return null
  const commit = COMMIT.test(b.commit) ? ` (${b.commit.slice(0, 7)})` : ''
  const system = SYSTEM.test(b.system) ? `, ${b.system}` : ''
  return `${b.version}${commit}${system}`
}

/**
 * The report a failed setup step offers for the maintainers. Like a
 * problem's report it is built from fixed words only: the step, the
 * request (with a built-in provider's name, never one a person chose),
 * the HTTP status, the cause code and its sentence, and the time. The key,
 * addresses, paths and any text the server or provider sent are never in it.
 */
export type SetupFacts = {
  step: 'vault' | 'connect'
  request: string
  status?: number
  code: string | null
  provider?: string | null
  /** When it failed, in ms. */
  at: number
}

// The step names the wizard shows. `connect` is the same page as the
// provider step, so the key stays and only the wording follows the merge.
const STEPS = { vault: 'Create your vault', connect: 'Choose a provider' } as const
const PROVIDERS = ['anthropic', 'ollama', 'ollama-cloud', 'openrouter', 'openai', 'openai-compatible']

/** The setup codes this app words itself, with their sentence. */
const SETUP_CODES: Record<string, string> = {
  age_missing: 'The encryption tool is not installed',
  needs_terminal: 'The key has to be made in a terminal',
  key_no_answer: 'No hardware key answered',
  key_check_failed: 'The key failed its encrypt and decrypt test',
  vault_exists: 'A vault key is already recorded',
  setup_in_progress: 'Another vault setup is running',
  vault_unreadable: 'The vault cannot be opened with the key',
  config_write_failed: 'The key could not be recorded in the settings',
  vault_locked: 'The vault is locked',
  vault_not_open: 'The vault is not open',
}

/** Requests the setup pages make, with the provider's name replaced unless it is a built-in one. */
function requestText(request: string): string {
  const m = /^POST \/api\/providers\/([^/]+)\/test$/.exec(request)
  if (m) return `POST /api/providers/${PROVIDERS.includes(m[1]!) ? m[1] : '…'}/test`
  return ['POST /api/setup/vault', 'POST /api/setup/vault/reopen', 'POST /api/providers', 'PUT /api/providers/default'].includes(request) ? request : 'other'
}

export function setupReport(f: SetupFacts, build: BuildInfo | null): Report {
  const code = f.code ?? ''
  const known = code in SETUP_CODES || knownCause(code)
  const provider = f.provider === undefined || f.provider === null ? null : PROVIDERS.includes(f.provider) ? f.provider : 'custom'
  const fields: [string, string | null][] = [
    ['Seal version', versionText(build)],
    ['Step', STEPS[f.step]],
    ['Provider', provider],
    ['Request', requestText(f.request)],
    ['Answer', typeof f.status === 'number' && Number.isInteger(f.status) ? `HTTP ${f.status}` : null],
    ['Cause', known ? SETUP_CODES[code] ?? causeSentence(code) : null],
    ['Cause code', known ? code : 'unrecognised'],
    ['Time', utc(new Date(f.at).toISOString())],
  ]
  const optional = new Set(['Provider'])
  const rows = fields.filter((r): r is [string, string] => r[1] !== null)
  const missing = fields.filter(([k, v]) => v === null && !optional.has(k)).map(([k]) => k.toLowerCase())
  const leftOut = `Left out: keys, addresses, file paths and the text Seal or the provider sent${missing.length ? `. Not available: ${missing.join(', ')}` : ''}`
  return { rows, text: rows.map(([k, v]) => `${k}: ${v}`).join('\n'), leftOut }
}
