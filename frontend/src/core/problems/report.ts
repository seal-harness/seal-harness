import type { BuildInfo, ProblemItem } from '../api/problems'
import { causeSentence, knownCause } from './words'

/**
 * The report a person copies for the maintainers. One function builds it:
 * the dialog shows its rows and Copy writes its text, so what is copied is
 * exactly what was shown.
 *
 * It picks each approved field by name and never copies a whole item:
 * Seal's version, the kind of source, the built-in provider type, the cause
 * code and its fixed sentence, the reference, the entry, times and the
 * count. Names, message text, files, secrets and the session id are never
 * in it. A field the server didn't send is left out, never guessed.
 */
export type Report = { rows: [string, string][]; text: string; leftOut: string }

const SOURCES = ['session', 'schedule', 'channel', 'clone']
const PROVIDERS = ['anthropic', 'ollama', 'ollama-cloud', 'openrouter', 'openai', 'openai-compatible']
/** Ids Seal makes itself: short, no spaces. Anything else is left out. */
const SEAL_ID = /^[A-Za-z0-9._:-]{1,80}$/
const COMMIT = /^[0-9a-f]{7,40}$/
/** Seal's version and system as the build writes them: "0.9.2", "linux-x86_64". */
const VERSION = /^\d+(\.\d+){0,5}$/
const SYSTEM = /^[a-z0-9]+-[a-z0-9_]+$/
/** The HTTP status a cause code implies; only where it implies exactly one. */
const STATUS: Record<string, number> = { 'provider-rate-limited': 429 }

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

export function problemReport(item: ProblemItem, build: BuildInfo | null): Report {
  const code = item.cause.code
  const time = utc(item.lastAt)
  const first = utc(item.firstAt)
  const happened = item.count === 1 ? 'once'
    : item.count > 1 ? `${item.count} times${first ? `, first ${first}` : ''}`
    : null
  const provider = item.providerType === null ? null : PROVIDERS.includes(item.providerType) ? item.providerType : 'custom'
  const fields: [string, string | null][] = [
    ['Seal version', versionText(build)],
    ['Source', SOURCES.includes(item.source.kind) ? item.source.kind : null],
    ['Provider', provider],
    ['Cause', causeSentence(code)],
    ['Cause code', knownCause(code) ? `${code}${STATUS[code] ? ` (HTTP ${STATUS[code]})` : ''}` : 'unrecognised'],
    ['Reference', item.ref !== null && SEAL_ID.test(item.ref) ? item.ref : null],
    ['Entry', item.entryId !== null && SEAL_ID.test(item.entryId) ? item.entryId : null],
    ['Time', time],
    ['Happened', happened],
  ]
  const rows = fields.filter((f): f is [string, string] => f[1] !== null)
  const missing = fields.filter((f) => f[1] === null).map(([k]) => k.toLowerCase())
  const leftOut = `Left out: names, message text, files, secrets and the session id${missing.length ? `. Not available: ${missing.join(', ')}` : ''}`
  return { rows, text: rows.map(([k, v]) => `${k}: ${v}`).join('\n'), leftOut }
}
