import { DecodeError, num, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

/** The four fields a proposal can fill. Branch and provider are not guessed. */
export type Guessable = 'repo' | 'agent' | 'model' | 'machine'

/** One proposal: the value to fill in, and how sure the decision model was of it. */
export type Guess = { value: string; probability: number }

export type Suggestions = Partial<Record<Guessable, Guess>>

/** Why one field got no proposal. A closed set of Seal's own words. */
export type SkipReason =
  | 'below-threshold'
  | 'only-one-machine'
  | 'no-control'
  | 'invalid-candidate'

/** Why the whole request proposed nothing. Also a closed set of Seal's own words. */
export type Why =
  | 'not-configured'
  | 'message-too-long'
  | 'no-open-fields'
  | 'unreadable'
  | 'no-usable-provider'
  | 'bad-open'
  | 'model-unreachable'
  | 'model-refused'

export type SuggestAnswer = {
  suggestions: Suggestions
  skipped: Partial<Record<Guessable, SkipReason>>
  why?: Why
}

const GUESSABLE: readonly Guessable[] = ['repo', 'agent', 'model', 'machine']
const SKIP_REASONS: readonly SkipReason[] = ['below-threshold', 'only-one-machine', 'no-control', 'invalid-candidate']
const WHYS: readonly Why[] = [
  'not-configured', 'message-too-long', 'no-open-fields', 'unreadable',
  'no-usable-provider', 'bad-open', 'model-unreachable', 'model-refused',
]

const isGuessable = (k: string): k is Guessable => (GUESSABLE as readonly string[]).includes(k)

/**
 * The server answers within its own 5 s decision deadline, so the client waits
 * longer than that: a slow model should produce an answer, not a client-side
 * "no answer in time".
 */
export const SUGGEST_DEADLINE_MS = 8_000

const path = '/api/sessions/suggest'

/** One bad field fails the whole answer, so this throws rather than returning a default. */
const malformed = (at: string, want: string): never => { throw new DecodeError(`${at || 'value'}: expected ${want}`) }

/** A guess's value must name something: an empty string names nothing. */
const value: Decoder<string> = (v, at = '') => {
  const s = str(v, at)
  return s.length > 0 ? s : malformed(at, 'a non-empty value')
}

/** A probability is a finite number in `[0, 1]`; anything else damages the whole answer. */
const probability: Decoder<number> = (v, at = '') => {
  const n = num(v, at)
  return n >= 0 && n <= 1 ? n : malformed(at, 'a probability between 0 and 1')
}

const guess: Decoder<Guess> = (v, at = '') => {
  if (typeof v !== 'object' || v === null || Array.isArray(v)) return malformed(at, 'an object with value and probability')
  const raw = v as Record<string, unknown>
  return { value: value(raw['value'], `${at}.value`), probability: probability(raw['probability'], `${at}.probability`) }
}

/**
 * `suggestions` is decoded strictly: one malformed guess discards the whole answer,
 * because a half-read answer would fill some fields while silently dropping others.
 * A key this client does not recognise is dropped instead — the wire may carry a
 * field a newer server learned to guess, and that must not cost the fields we do
 * know (the same rule as `why` and `skipped` below).
 */
const suggestions: Decoder<Suggestions> = (v, at = '') => {
  if (v === undefined || v === null) return {}
  if (typeof v !== 'object' || Array.isArray(v)) return malformed(at, 'an object of guesses')
  const out: Suggestions = {}
  for (const [k, g] of Object.entries(v)) {
    if (isGuessable(k)) out[k] = guess(g, `${at}.${k}`)
  }
  return out
}

/**
 * `skipped` is decoded strictly: a value that is not a string is a malformed field
 * and fails the whole answer (one malformed field discards all).
 *
 * An unrecognised *string* is different, and deliberately tolerated: the enum is
 * closed in this type and open on the wire, so a newer server explaining one field
 * in a word this client has not learned must not cost the other three fields. An
 * unrecognised key (a field this client cannot guess) is dropped for the same
 * reason. Neither is a *malformed* field — the shape is right, the vocabulary is
 * newer.
 */
const skipped: Decoder<Partial<Record<Guessable, SkipReason>>> = (v, at = '') => {
  if (v === undefined || v === null) return {}
  if (typeof v !== 'object' || Array.isArray(v)) return malformed(at, 'an object of reasons')
  const out: Partial<Record<Guessable, SkipReason>> = {}
  for (const [k, reason] of Object.entries(v)) {
    if (!isGuessable(k)) continue
    if (typeof reason !== 'string') return malformed(`${at}.${k}`, 'a skip reason string')
    if ((SKIP_REASONS as readonly string[]).includes(reason)) out[k] = reason as SkipReason
  }
  return out
}

/**
 * `why` follows the same rule as `skipped`: a non-string is malformed and fails the
 * answer; an unrecognised string becomes `undefined` rather than turning "nothing to
 * suggest" into "Seal failed".
 */
const why: Decoder<Why | undefined> = (v, at = '') => {
  if (v === undefined || v === null) return undefined
  if (typeof v !== 'string') return malformed(at, 'a reason string')
  return (WHYS as readonly string[]).includes(v) ? (v as Why) : undefined
}

const emptyAnswer = (): SuggestAnswer => ({ suggestions: {}, skipped: {} })

/**
 * Reads one answer. A `null`, empty or non-object body means "nothing to suggest" and
 * is **not** a failure: the requirements forbid surfacing a failed proposal as an
 * error, so only a body that is an object but carries a malformed field fails.
 */
const answer: Decoder<SuggestAnswer> = (v, at = '') => {
  if (typeof v !== 'object' || v === null || Array.isArray(v)) return emptyAnswer()
  const raw = v as Record<string, unknown>
  const reason = why(raw['why'], `${at}.why`)
  return {
    suggestions: suggestions(raw['suggestions'], `${at}.suggestions`),
    skipped: skipped(raw['skipped'], `${at}.skipped`),
    ...(reason === undefined ? {} : { why: reason }),
  }
}

/** The `known` half of the body: `repo` is left out entirely when there is no repo. */
function known(repo: string | undefined): { repo?: string } {
  // Whitespace is never part of a repository address, so a blank one means "none":
  // send `{}`, not `repo: ''`, so the server cannot read an empty address as a value.
  const trimmed = repo?.trim() ?? ''
  return trimmed === '' ? {} : { repo: trimmed }
}

export type SuggestRequest = {
  message: string
  open: readonly Guessable[]
  known: { repo?: string }
}

/**
 * Ask Seal which fields the message suggests. The body is exactly `{ message, open,
 * known }`; `open` says which fields the page will still accept a guess for, and
 * `known.repo` narrows the model candidates to that repository's provider.
 * `signal` cancels the request when a newer ask starts or Start is pressed.
 */
export function askSuggest(
  ports: Ports,
  req: SuggestRequest,
  signal?: AbortSignal,
): Promise<Result<SuggestAnswer>> {
  return request(
    ports,
    { method: 'POST', path, body: { message: req.message, open: [...req.open], known: known(req.known.repo) } },
    answer,
    SUGGEST_DEADLINE_MS,
    signal,
  )
}
