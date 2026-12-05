import { uploadAttachment } from '../api/attachments'
import type { Guessable } from '../api/suggest'
import { attachmentLimits } from '../attachments/limits'
import { createTray, type Tray } from '../attachments/tray'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { ModelOption } from './choices'
import type { AgentFile } from './setup'
import { GUESS_ORDER, type Touched } from './suggest'
import { createSuggestions, type SuggestionsStore } from './suggestions'

/**
 * The New session page's form, its attachments and its proposals, kept for as
 * long as this browser tab lives.
 *
 * The page itself is unmounted on every route change, so anything in `useState`
 * there is lost the moment a person looks at another tab: the message survives
 * (it is a draft, kept in the tab's own storage) but the repository, agent,
 * model, branch, machine, the attached files and any guess Seal proposed would
 * not. Coming back then showed a half-filled form with the guesses gone and,
 * worse, asked the decision model the same question again. So the form lives
 * here, beside `attachmentLimits`' idiom, one instance per `Ports`.
 *
 * What is *not* here: the lists the page reads (agents, providers, models,
 * repositories, machines, branches). Those are re-read on each visit, which is
 * what shows a repository added in Settings meanwhile.
 */

/** Whether each field was set by hand, which no guess may overwrite. */
export type FormState = {
  repo: string
  agentId: string | null
  noAgent: boolean
  model: ModelOption | null
  machine: string | null
  branch: string
  frontMatter: boolean
  agentFile: AgentFile | null
  /** The fields a guess filled, in the page's own order. */
  guessed: readonly Guessable[]
  /** What the summary line says; '' when there is nothing to say. */
  announce: string
  touched: Touched
  /** The remembered choices were already brought back into this form. */
  restored: boolean
  /**
   * Bumped by `reset()`. The page's restore effect depends on it, so a reset
   * makes the remembered choices come back even if the page stayed mounted.
   */
  generation: number
}

/** A first visit's form: nothing chosen, so Seal's own defaults apply. */
export const emptyNewSession: FormState = {
  repo: '',
  agentId: null,
  noAgent: false,
  model: null,
  machine: null,
  branch: '',
  frontMatter: true,
  agentFile: null,
  guessed: [],
  announce: '',
  touched: {},
  restored: false,
  generation: 0,
}

/** What a guess may write: values only, never the marks that say a person chose them. */
export type FormPatch = Partial<Omit<FormState, 'touched' | 'guessed' | 'announce' | 'restored' | 'generation'>>

export type FormStore = Store<FormState> & {
  /** The person set these by hand, so a later guess leaves them alone. */
  setRepo(repo: string): void
  setAgent(agentId: string | null): void
  setNoAgent(noAgent: boolean): void
  setModel(model: ModelOption | null): void
  setMachine(machine: string | null): void
  setBranch(branch: string): void
  setFrontMatter(on: boolean): void
  setAgentFile(file: AgentFile | null): void
  /** Write values a guess or a clear produced. They are not marked as the person's. */
  put(patch: FormPatch): void
  setGuessed(fields: readonly Guessable[]): void
  setAnnounce(text: string): void
  /** The remembered choices have been brought into this form; do it once. */
  setRestored(): void
  /** A session was just started: the form starts over, and restores next visit. */
  reset(): void
}

export type NewSession = {
  form: FormStore
  suggestions: SuggestionsStore
  /** Files wait here until a session exists, so a visit to another tab keeps them. */
  tray: Tray
  /** Tell the suggestion store whether Seal offers the feature right now. */
  enableSuggest(on: boolean): void
}

const sameFields = (a: readonly Guessable[], b: readonly Guessable[]): boolean =>
  a.length === b.length && a.every((g, i) => g === b[i])

/** `guessed` in the page's own order, so two answers that mark the same fields compare equal. */
const ordered = (fields: readonly Guessable[]): Guessable[] => GUESS_ORDER.filter((g) => fields.includes(g))

/**
 * The one New session form for this tab. It outlives the page on purpose: see
 * the module comment. `reset()` is what makes the next visit a first visit.
 */
export function createNewSession(ports: Ports): NewSession {
  const store = createStore<FormState>(emptyNewSession)
  const limits = attachmentLimits(ports)
  const tray = createTray({
    upload: (sid, file, uploadId, onProgress) => uploadAttachment(ports, sid, file, uploadId, onProgress),
    newId: ports.ids.next,
    limits: limits.limits,
    limitsReady: limits.ready,
  }, null)
  // Read at ask time, not captured: the gateway's feature list arrives over the
  // socket after the first render, so a value captured when the page renders is
  // always false in a real page and the feature would never ask anything.
  let suggestOn = false
  const suggestions = createSuggestions(ports, () => suggestOn)

  /** Change `field` and mark it as the person's own at the same time. */
  const touchedBy = <K extends keyof FormState>(field: Guessable, key: K, value: FormState[K]) =>
    store.update((f) => ({ ...f, [key]: value, touched: { ...f.touched, [field]: true } }))

  return {
    form: {
      get: store.get,
      subscribe: store.subscribe,
      setRepo: (repo) => touchedBy('repo', 'repo', repo),
      setAgent: (agentId) => touchedBy('agent', 'agentId', agentId),
      setNoAgent: (noAgent) => touchedBy('agent', 'noAgent', noAgent),
      setModel: (model) => touchedBy('model', 'model', model),
      setMachine: (machine) => touchedBy('machine', 'machine', machine),
      // The branch and the front-matter switch are not guessed, so nothing reads
      // their mark; they are written plainly.
      setBranch: (branch) => store.update((f) => (f.branch === branch ? f : { ...f, branch })),
      setFrontMatter: (frontMatter) => store.update((f) => (f.frontMatter === frontMatter ? f : { ...f, frontMatter })),
      setAgentFile: (agentFile) => store.update((f) => (f.agentFile === agentFile ? f : { ...f, agentFile })),
      put(patch) {
        store.update((f) => {
          const next = { ...f, ...patch }
          // Nothing changed: republishing would re-run the page's merge effect with
          // a new object, and the merge would be asked to merge the same answer again.
          const same = (Object.keys(patch) as (keyof FormPatch)[]).every((k) => f[k] === patch[k])
          return same ? f : next
        })
      },
      setGuessed(fields) {
        const next = ordered(fields)
        store.update((f) => (sameFields(f.guessed, next) ? f : { ...f, guessed: next }))
      },
      setAnnounce(announce) {
        store.update((f) => (f.announce === announce ? f : { ...f, announce }))
      },
      setRestored() {
        store.update((f) => (f.restored ? f : { ...f, restored: true }))
      },
      reset() {
        store.update((f) => ({ ...emptyNewSession, generation: f.generation + 1 }))
        suggestions.reset()
        tray.reset()
      },
    },
    suggestions,
    tray,
    enableSuggest: (on) => { suggestOn = on },
  }
}

const shared = new WeakMap<Ports, NewSession>()

/** The one New session form for this tab, shared by every render of the page. */
export function newSession(ports: Ports): NewSession {
  let s = shared.get(ports)
  if (!s) {
    s = createNewSession(ports)
    shared.set(ports, s)
  }
  return s
}
