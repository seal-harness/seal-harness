import type { Agent } from '../api/agents'
import type { Guessable, Suggestions } from '../api/suggest'
import { isCommand } from '../drafts/drafts'
import { chosenMachine, type MachinePicker } from '../machines/picker'
import type { ModelOption } from './choices'
import type { ModelFacts } from './modelBox'

/**
 * Turning one answer from Seal into the new-session form: which fields it may
 * still fill, what each field effectively shows, and how a guess is applied or
 * taken back. Every function here is pure, with no clock, no network and no
 * page: the precedence rule lives in `mergeGuesses` alone, so there is one
 * place to read it and one place to test it.
 */

/**
 * Exactly the new-session page's own state, named. The provider is not here:
 * the page has no setter for it, and a model guess always carries its provider,
 * so a provider is only ever written as part of an atomic `model` guess.
 */
export type FormValues = {
  repo: string // '' = no repository
  agentId: string | null // null = Seal's default, or the repository's own agent
  noAgent: boolean // true = "None", the only way to run without an agent
  model: ModelOption | null
  machine: string | null
}

/**
 * The values remembered for the next new session, per field, typed per field
 * because a remembered model is a provider and a model, not a string. Clearing
 * a guess restores this where it exists (repository, model) and leaves the
 * field empty where it does not (agent, machine).
 */
export type Baseline = {
  repo?: string
  /** null = "Seal's default agent, or the repository's own". */
  agent?: string | null
  model?: ModelOption | null
  machine?: string | null
}

/** The wire value of the server's synthetic "no agent" candidate. It is a page
 *  STATE, not an id: the picker's own sentinel is a different string, on purpose,
 *  so a real agent def can never be mistaken for it. */
export const NONE_AGENT = 'none'

/** Fields the person has set by hand, which no guess ever changes. */
export type Touched = Partial<Record<Guessable, true>>

/** Fields whose guess the person took back, which are never filled again. */
export type Cleared = Partial<Record<Guessable, true>>

/** Everything the effective value of a field depends on beyond the form itself. */
export type EffectiveCtx = {
  agents: readonly Agent[]
  picker: MachinePicker
  hasRepo: boolean
  /** The agent picker renders "None" while true, so `effective('agent')` needs it. */
  noAgent: boolean
  defaultProvider: string | null
  defaultAgentId: string | null
  /** An empty model box means the agent's model, else the default's, which only the box knows. */
  modelFacts: ModelFacts
}

/** The four fields, in the order the page shows them, so every result has one order. */
export const GUESS_ORDER: readonly Guessable[] = ['repo', 'agent', 'model', 'machine']

/**
 * Whether a message says enough to propose fields for. A slash command is run
 * rather than sent to an agent, so it says nothing; four words is the boundary
 * ("a few words", and a three-word message gives a decision model too little to
 * beat the remembered value with).
 */
export function worthAsking(text: string): boolean {
  if (isCommand(text)) return false
  return text.trim().split(/\s+/).filter((word) => word !== '').length >= 4
}

/**
 * The fields worth proposing for: those the person has not set or cleared, and
 * whose control can carry a marker. The machine picker only exists when there
 * is a choice to make, and an agent file takes the agent picker's place.
 */
export function openFields(
  v: FormValues,
  t: Touched,
  c: Cleared,
  shown: { machine: boolean; agentFile: boolean },
): Guessable[] {
  // Only `touched` and `cleared` mean "a field the person owns"; a value that was
  // guessed or restored is still fair game. The two `shown` cases are about the
  // control, not the choice: no marker can sit beside a control that is not
  // there. "None" is checked here as well as in `touched`, because it is a
  // hand-set state whose agent picker would otherwise read a guess as an un-set.
  return GUESS_ORDER.filter((g) => {
    if (t[g] === true || c[g] === true) return false
    // A repository owns its agent, so with one set there is no agent question to
    // ask: Seal decides between the repository's `.agents/agents.md` and its own
    // default only after the clone. Asking would spend an option on an answer
    // that is always discarded, and (with a small agent list) could be the whole
    // reason the request's option budget is spent.
    if (g === 'agent') {
      return !shown.agentFile && !v.noAgent && v.repo.trim() === ''
    }
    if (g === 'machine') return shown.machine
    return true
  })
}

/** A guess's own encoding of a model, as the wire names it. */
const asWire = (m: ModelOption): string => `${m.provider}::${m.model}`

/** The provider and model an agent brings, when it names both. */
function agentModel(agents: readonly Agent[], id: string | null): ModelOption | null {
  const a = id === null ? undefined : agents.find((x) => x.id === id)
  return a?.provider && a.model ? { provider: a.provider, model: a.model } : null
}

/** The default provider's default model, which an empty model box falls back to. */
function defaultProviderModel(ctx: EffectiveCtx): ModelOption | null {
  const p = ctx.modelFacts.providers.find((x) => x.name === ctx.defaultProvider)
    ?? ctx.modelFacts.providers.find((x) => x.isDefault)
  return p?.defaultModel ? { provider: p.name, model: p.defaultModel } : null
}

/**
 * What a field is *effectively* set to, in the guess's own encoding, so that a
 * guess can be compared with what the page would show and send rather than with
 * a state value that means "let Seal decide":
 *
 * - `agentId: null` without a repository shows Seal's default agent, so a guess
 *   of that default changes nothing; with a repository it runs the repository's
 *   own agent, which the client cannot name, so nothing is claimed there and a
 *   guess of any agent id is applied and marked.
 * - `noAgent` shows "None"; it compares unlike any agent id, which is why a guess
 *   takes it back to a named agent.
 * - `machine: null` is the picker's default, never the empty choice.
 * - `model: null` is the chosen agent's model, else the default agent's, else the
 *   default provider's — and with a repository's own agent in play, unknown.
 */
export function effective(g: Guessable, v: FormValues, ctx: EffectiveCtx): string | null {
  switch (g) {
    case 'repo':
      return v.repo
    case 'agent':
      // A guessed `none` is the page's "None" state, so it compares in that state's
      // own encoding -- otherwise guessing "None" on a page already showing "None"
      // would look like a change and be marked (and the summary row would claim a
      // guess for a field nobody changed).
      if (v.noAgent || ctx.noAgent) return NONE_AGENT
      if (v.agentId !== null) return v.agentId
      return ctx.hasRepo ? null : ctx.defaultAgentId
    case 'model':
      if (v.model !== null) return asWire(v.model)
      {
        const chosen = agentModel(ctx.agents, v.agentId)
        if (chosen !== null) return asWire(chosen)
      }
      // An empty box with a repository may show the repository agent's own model,
      // which the client cannot know, so nothing is claimed about it there.
      if (ctx.hasRepo) return null
      {
        const fallback = agentModel(ctx.agents, ctx.defaultAgentId) ?? defaultProviderModel(ctx)
        return fallback === null ? null : asWire(fallback)
      }
    case 'machine':
      return chosenMachine(ctx.picker, v.machine) ?? ctx.picker.defaultName
  }
}

/**
 * The form with one guess applied, or null when the value names nothing: a model
 * wire value is `provider::model` and is split at the **first** `::`, so the
 * provider and model are always written together. Setting an agent also takes
 * back "None", because a guess is an agent, not the absence of one.
 */
function applyGuess(g: Guessable, v: FormValues, value: string): FormValues | null {
  switch (g) {
    case 'repo':
      // Whitespace is never part of an address, so a blank one names nothing.
      return value.trim() === '' ? null : { ...v, repo: value.trim() }
    case 'agent':
      // The server's agent list ends with a synthetic `none` candidate: "run
      // without an agent at all". It is a page STATE (`noAgent`), not an agent
      // id -- writing `agentId: 'none'` would name a def that does not exist, and
      // the picker would render a blank. So `none` maps to the state, and every
      // other value is a real id.
      return value === NONE_AGENT
        ? { ...v, agentId: null, noAgent: true }
        : { ...v, agentId: value, noAgent: false }
    case 'model': {
      const at = value.indexOf('::')
      if (at <= 0) return null
      const provider = value.slice(0, at)
      const model = value.slice(at + 2)
      return model === '' ? null : { ...v, model: { provider, model } }
    }
    case 'machine':
      return { ...v, machine: value }
  }
}

/**
 * The one place the precedence rule lives. For each field, in page order:
 *
 * - a field the person set (`t`) or took a guess back from (`c`) is unchanged;
 * - a field whose control is focused or has an open listbox (`skip`) is
 *   unchanged, so a guess never lands under the pointer;
 * - a guess equal to the field's effective value is a no-op: unchanged, and not
 *   marked, because the page would otherwise claim it changed something;
 * - otherwise the guess is applied and marked.
 *
 * A newer guess replaces an older one, because a field that was never touched
 * holds nothing that a guess must not overwrite — only `touched` and `cleared`
 * say that. The marked set is answered per answer, not remembered, so a guess
 * that no longer applies stops being marked.
 *
 * One consequence to know before wiring the page: a field a guess already filled
 * shows exactly that guess, so the *same* answer arriving again is a no-op and
 * marks nothing. The signature cannot say otherwise — it is given `touched` and
 * `cleared`, not "was guessed before" — so a page that replaces its standing
 * marks with this answer's set must carry a mark over when that field did not
 * change, or the summary line would flicker off between identical answers.
 *
 * Fields are applied in page order, so a repository guess in this same answer
 * makes the agent and model guesses that follow be judged against a form that
 * now has a repository.
 */
export function mergeGuesses(
  v: FormValues,
  b: Baseline,
  s: Suggestions,
  t: Touched,
  c: Cleared,
  ctx: EffectiveCtx,
  skip: ReadonlySet<Guessable>,
): { values: FormValues; guessed: Set<Guessable> } {
  // The baseline is in the signature because it is the other half of the
  // precedence rule's state, but merging never reads it: a restored value is
  // already the field's own value, which `effective` compares against.
  void b
  let values = v
  const guessed = new Set<Guessable>()
  for (const g of GUESS_ORDER) {
    if (t[g] === true || c[g] === true || skip.has(g)) continue
    const guess = s[g]
    if (guess === undefined || guess.value === '') continue
    const here: EffectiveCtx = { ...ctx, hasRepo: ctx.hasRepo || values.repo.trim() !== '' }
    // A repository OWNS its agent. With a repository set and no agent chosen by
    // hand, the effective agent is "the repository's own" -- its
    // `.agents/agents.md` when it has one, Seal's default when it does not -- and
    // Seal only discovers which AFTER the clone. So naming a specific agent here
    // cannot be right: it would pin an id and silently disable the repository's
    // agent, which is the hazard design §8.1 set out to avoid. Only "None"
    // survives, because that is a real choice a repository does not override.
    if (g === 'agent' && here.hasRepo && guess.value !== NONE_AGENT) continue
    if (guess.value === effective(g, values, here)) continue
    const next = applyGuess(g, values, guess.value)
    if (next === null) continue
    values = next
    guessed.add(g)
  }
  return { values, guessed }
}

/**
 * Taking back one guess: the remembered value where there is one (repository,
 * model), and empty where there is not (agent, machine). A cleared agent is
 * Seal's default — or the repository's own — never "None".
 */
export function clearGuess(g: Guessable, v: FormValues, b: Baseline): FormValues {
  switch (g) {
    case 'repo':
      return { ...v, repo: b.repo ?? '' }
    case 'agent':
      return { ...v, agentId: b.agent ?? null, noAgent: false }
    case 'model':
      return { ...v, model: b.model ?? null }
    case 'machine':
      return { ...v, machine: b.machine ?? null }
  }
}
