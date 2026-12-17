import type { ApiError, Result } from '../api/client'
import { saveProvider, setDefaultProvider, testProvider, updateProvider, type NewProvider } from '../api/providers'
import { checkRepo, createRepo, listRepos, updateRepo, type Repo } from '../api/repos'
import { createVault, getSetup, reopenVault, setLocalExecution, startOverVault, useExistingKey, type ProviderCard, type RecoveryKeyInput, type SetupState, type SetupStep, type VaultSpec } from '../api/setup'
import type { Ports } from '../ports'
import { createResource, type Resource } from '../resources/resource'
import { repoChangeBody, splitAddress, wizardRepoBody, type NewRepoForm } from '../settings/repos'
import type { RepoCheckState } from '../settings/repos'
import { createStore, type Store } from '../store'

export type SetupPage = 'vault' | 'provider' | 'repository' | 'machines' | 'done'

/**
 * Why the vault wasn't made or opened. A cause with its own screen is told
 * only by the code the server sent; anything else keeps the general card
 * with the server's fixed sentence.
 */
export type VaultFailure = {
  kind: 'needs-tool' | 'cannot-open' | 'needs-terminal' | 'no-answer' | 'other' | 'unknown'
  code: string | null
  /** When it failed, in ms. */
  at: number
  message: string
  hint?: string
  status?: number
  request: string
}

export type ConnectState =
  | { phase: 'idle' }
  | { phase: 'saving' }
  | { phase: 'testing'; saved: boolean }
  /**
   * The test passed; `verified` when Seal really asked the provider, which `latencyMs` then times
   * and `modelNames` lists (empty otherwise).
   */
  | { phase: 'connected'; saved: boolean; models: number | null; verified: boolean; latencyMs: number | null; modelNames: string[] }
  /** The test ran and did not pass; `cause` is its code. */
  | { phase: 'test-failed'; saved: boolean; cause: string; at: number }
  /** A request failed; `stage` says which, so nothing is claimed beyond it. */
  | { phase: 'failed'; saved: boolean; stage: 'save' | 'default' | 'test'; error: ApiError; at: number }

/**
 * The optional repository step. `added` carries the `Repo` the server returned,
 * because `checkFailureSentence`'s `not-found` and `secret-missing` sentences
 * name the owner and repository. `failed` carries `stage` for the same reason
 * `ConnectState` does: without it "Try again" cannot know what to repeat, and a
 * failed replace would wrongly claim nothing was stored when the old token is
 * still in place.
 */
export type RepoStepState =
  | { phase: 'idle' }
  | { phase: 'adding' }
  | { phase: 'added'; repo: Repo; check: RepoCheckState }
  | { phase: 'failed'; stage: 'add' | 'replace' | 'check'; error: ApiError; at: number }

export type SetupFlowState = {
  load: 'loading' | 'ready' | 'failed'
  data: SetupState | null
  error: ApiError | null
  /** null until the first answer. */
  page: SetupPage | null
  /** Setup was already complete when the app opened, or the person chose to go on. */
  open: boolean
  vaultBusy: boolean
  vaultFailure: VaultFailure | null
  provider: string | null
  connect: ConnectState
  /** Why going on without a working provider did not work: the chosen one could not be made the default. */
  skipFailure: ApiError | null
  /** The optional repository step. */
  repo: RepoStepState
  /** The registered repositories, read on entering the step and after a write. */
  repos: Resource<Repo[]>
  /**
   * The local-execution answer the operator has staged on the machine page:
   * null until they choose. Nothing is written until `setLocalAllowed` is
   * called (pressing Record this choice).
   */
  localChoice: boolean | null
  localBusy: boolean
  /** The server's refusal, or null. */
  localFailure: ApiError | null
  /** Recorded, but naming a default machine failed. */
  localDefaultFailed: boolean
  /** The machine that became the default when local was turned off. */
  localDefault: string | null
}


/** The address parts of a stored repository, for a token replacement. */
function addressParts(r: Repo): { owner: string; name: string } {
  const a = splitAddress(r.url)
  return { owner: a?.owner ?? '', name: a?.name ?? '' }
}

/** The repository list before the step opens: nothing loaded, nothing claimed. */
const EMPTY_REPOS: Resource<Repo[]> = { phase: 'loading' }

export const REOPEN_REQUEST = 'POST /api/setup/vault/reopen'
export const USE_KEY_REQUEST = 'POST /api/setup/vault/use-key'
export const START_OVER_REQUEST = 'POST /api/setup/vault/start-over'

export function vaultFailure(error: ApiError, request: string, at: number): VaultFailure {
  const base = {
    code: error.code ?? null, at, message: error.message, request,
    ...(error.hint ? { hint: error.hint } : {}), ...(error.status ? { status: error.status } : {}),
  }
  if (error.kind === 'unknown') return { kind: 'unknown', ...base }
  switch (error.code) {
    case 'age_missing': return { kind: 'needs-tool', ...base }
    case 'needs_terminal': return { kind: 'needs-terminal', ...base }
    case 'key_no_answer': return { kind: 'no-answer', ...base }
    case 'vault_unreadable': return { kind: 'cannot-open', ...base }
    // On reopen the recorded key is the one that can't open the vault; on create it is a new key that failed its test.
    case 'key_check_failed': return { kind: request === REOPEN_REQUEST ? 'cannot-open' : 'other', ...base }
    default: return { kind: 'other', ...base }
  }
}

/**
 * When Seal refused one field of "My own key", which one and why: its
 * message then starts with the field's name (`recipient:`, `identity_path:`).
 */
export function vaultFieldError(f: VaultFailure | null): { field: 'recipient' | 'identity_path' | 'identity_text'; message: string } | null {
  const m = f?.message.match(/^(recipient|identity_path|identity_text):\s*(.*)$/s)
  if (!m) return null
  return { field: m[1] as 'recipient' | 'identity_path' | 'identity_text', message: m[2] || 'This value was refused.' }
}

/** The vault-closed answer of a failed request, if it is one: the vault is
 *  `locked` (reopening helps) or `missing`. Shared by both steps. */
export function vaultClosedIn(error: ApiError): 'locked' | 'missing' | null {
  if (error.code === 'vault_locked') return 'locked'
  if (error.code !== 'vault_not_open') return null
  return error.state === 'missing' ? 'missing' : 'locked'
}

/** A key save refused because no vault is open. The connect step's own case. */
export function vaultClosed(state: ConnectState): 'locked' | 'missing' | null {
  return state.phase === 'failed' && state.stage === 'save' ? vaultClosedIn(state.error) : null
}

const KNOWN_STEPS = ['vault', 'provider', 'repository', 'machines']

/**
 * Required steps a newer server reports that this app has no page for and
 * that are not ready. They are finished in the terminal (`seal tui`).
 */
export const unknownSteps = (data: SetupState): SetupStep[] =>
  data.steps.filter((s) => s.required && s.status !== 'ready' && !KNOWN_STEPS.includes(s.id))

export const stepOf = (data: SetupState | null, id: string): SetupStep | undefined => data?.steps.find((s) => s.id === id)

/** Ollama states that mean it can't be used right now. Unknown or not-yet-checked never block. */
export function providerBlocked(card: ProviderCard | undefined): boolean {
  return card?.readiness === 'not-installed' || card?.readiness === 'not-running' || card?.readiness === 'no-models'
}

/** Local Ollama needs no key; everything else not yet set up does. */
export const needsKey = (card: ProviderCard): boolean => !card.configured && card.id !== 'ollama'

export type ConnectInput = { apiKey?: string; name?: string; baseUrl?: string }

export type SetupFlow = Store<SetupFlowState> & {
  reload(): Promise<void>
  createVault(spec: VaultSpec): Promise<void>
  reopenVault(): Promise<void>
  /** Record a key the operator already has; the server tests it first. */
  useKey(input: RecoveryKeyInput): Promise<void>
  /** Move the broken vault file aside and create a fresh one. */
  startOver(spec: VaultSpec): Promise<void>
  /** Choose a provider. The page stays: choosing and connecting are one task,
   *  so this also resets the connect state the previous provider left behind. */
  selectProvider(id: string): void
  /** The completion page's "Fix this" on the Provider row. */
  toProvider(): void
  /** Save (when needed), make it the default, then test. The key is only passed through. */
  connect(input: ConnectInput): Promise<void>
  test(): Promise<void>
  /** Make a model the provider listed its default model. */
  chooseModel(model: string): Promise<Result<unknown>>
  /** Reopen the vault after a key save it refused; the key is typed again. */
  reopenForKey(): Promise<void>
  toVault(): void
  /** The provider page's Back: the vault is the step before it. */
  backToVault(): void
  /** Finish Connect: go on to the optional repository step. */
  finish(): Promise<void>
  /** Register the repository and store its token, then check access. */
  addRepo(form: NewRepoForm): Promise<void>
  /** Re-read the access check for the repository the step added. */
  checkRepo(): Promise<void>
  /** Replace the token under the same vault key, then check again. Every
   *  repository using that name follows the new token. */
  replaceToken(token: string): Promise<void>
  /** Leave the optional step without a repository: to the completion page. */
  skipRepo(): void
  /** Leave the optional step with a repository registered: to the completion
   *  page. Not `finish()`, which is Connect's route *to* this step. */
  toDone(): void
  /** From the completion page: open the step ready to register another. */
  toRepository(): void
  /** On to the optional machine step (from the repository step), or back to it. */
  toMachines(): void
  /** Leave the machine step without recording anything: to the completion page. */
  skipMachines(): void
  /** Stage the answer on the machine page. Nothing is written until setLocalAllowed. */
  stageLocal(allow: boolean | null): void
  /** Record the one-time local-execution choice; reloads setup state after. */
  setLocalAllowed(allow: boolean): Promise<void>
  /** After a successful add: back to an empty form for another repository. */
  addAnother(): void
  /** The last page's Check again: read setup and test the provider again. */
  recheck(): Promise<void>
  enter(): void
  /**
   * Go on without a working provider: the chosen one becomes the default, so
   * the server counts setup as done and a reload goes straight in.
   */
  skip(): Promise<void>
}

function firstPage(data: SetupState): SetupPage {
  return stepOf(data, 'vault')?.status === 'ready' ? 'provider' : 'vault'
}

function preselect(data: SetupState): string | null {
  const cards = data.providers
  return (cards.find((c) => c.isDefault) ?? cards.find((c) => c.configured && !providerBlocked(c)) ?? cards[0])?.id ?? null
}

export function createSetupFlow(ports: Ports): SetupFlow {
  const store = createStore<SetupFlowState>({
    load: 'loading', data: null, error: null, page: null, open: false,
    vaultBusy: false, vaultFailure: null, provider: null, connect: { phase: 'idle' }, skipFailure: null,
    // Built when the step opens, NOT here: `createResource` reloads at
    // construction, and this flow is built before the gate's `open` early
    // return — so a resource here would GET /api/repos on every app load,
    // including for a returning operator. See `loadRepos`.
    repos: EMPTY_REPOS, repo: { phase: 'idle' },
    localChoice: null, localBusy: false, localFailure: null, localDefaultFailed: false, localDefault: null,
  })
  const patch = (p: Partial<SetupFlowState>) => store.update((s) => ({ ...s, ...p }))
  /**
   * The repository list, read on entering the step and after each write. It
   * follows `repos-changed` from the page, not from here: `SetupGate` renders
   * outside the live connection, so `useLive()` would throw.
   */
  const loadRepos = () => {
    const r = createResource(() => listRepos(ports))
    store.update((s) => ({ ...s, repos: r.get() }))
    const off = r.subscribe(() => store.update((s) => ({ ...s, repos: r.get() })))
    void r.reload()
    return off
  }
  /**
   * One access check, then the state it leaves. A *failed check* keeps the
   * step in `added` — the repository really was registered, and it is fixed in
   * place. Only a check that never answered becomes `check: { phase: 'failed' }`,
   * which is a different sentence on the page.
   */
  const runCheck = async (repo: Repo) => {
    const r = await checkRepo(ports, repo.id)
    const check: RepoCheckState = r.ok ? { phase: 'done', result: r.value } : { phase: 'failed', error: r.error }
    store.update((s) => (s.repo.phase === 'added' ? { ...s, repo: { ...s.repo, check } } : s))
  }
  let latest = 0
  /** The name the selected provider is saved under (an OpenAI-compatible one is named by the person). */
  let savedName: string | null = null

  const reload = async () => {
    const mine = ++latest
    patch({ load: 'loading' })
    const r = await getSetup(ports)
    if (mine !== latest) return
    if (!r.ok) { patch({ load: 'failed', error: r.error }); return }
    const s = store.get()
    const data = r.value
    if (s.page === null) {
      // Already set up when the app opened: go straight in.
      patch({ load: 'ready', data, error: null, page: firstPage(data), open: data.required_complete, provider: preselect(data) })
      return
    }
    const page = s.page === 'vault' && stepOf(data, 'vault')?.status === 'ready' ? 'provider' : s.page
    patch({ load: 'ready', data, error: null, page, provider: s.provider ?? preselect(data) })
  }

  const runVault = async (request: string, call: () => Promise<Result<unknown>>) => {
    if (store.get().vaultBusy) return
    patch({ vaultBusy: true, vaultFailure: null })
    const r = await call()
    if (!r.ok) { patch({ vaultBusy: false, vaultFailure: vaultFailure(r.error, request, ports.clock.now()) }); return }
    await reload()
    patch({ vaultBusy: false })
  }

  const card = () => store.get().data?.providers.find((c) => c.id === store.get().provider)

  const test = async () => {
    const name = savedName ?? store.get().provider
    if (!name) return
    const saved = 'saved' in store.get().connect ? (store.get().connect as { saved: boolean }).saved : false
    patch({ connect: { phase: 'testing', saved } })
    const r = await testProvider(ports, name)
    const at = ports.clock.now()
    patch({
      connect: !r.ok ? { phase: 'failed', saved, stage: 'test', error: r.error, at }
        : r.value.ok ? { phase: 'connected', saved, models: r.value.models, verified: r.value.verified, latencyMs: r.value.verified ? r.value.latencyMs : null, modelNames: r.value.verified ? r.value.modelNames : [] }
        : { phase: 'test-failed', saved, cause: r.value.cause ?? 'unknown', at },
    })
    void reload()
  }

  return {
    get: store.get,
    subscribe: store.subscribe,
    reload,
    createVault: (spec) => runVault('POST /api/setup/vault', () => createVault(ports, spec)),
    reopenVault: () => runVault(REOPEN_REQUEST, () => reopenVault(ports)),
    useKey: (input) => runVault(USE_KEY_REQUEST, () => useExistingKey(ports, input)),
    startOver: (spec) => runVault(START_OVER_REQUEST, () => startOverVault(ports, spec)),
    async reopenForKey() {
      // Called from the provider page and from the repository step. It returns
      // to wherever the person was; a failed reopen goes to the vault card,
      // which is the only place that can fix it.
      const from = store.get().page
      await runVault(REOPEN_REQUEST, () => reopenVault(ports))
      patch(store.get().vaultFailure
        ? { page: 'vault' }
        : { page: from === 'repository' ? 'repository'
          : from === 'machines' ? 'machines' : 'provider', connect: { phase: 'idle' } })
    },
    toVault: () => patch({ page: 'vault', vaultFailure: null }),
    backToVault: () => patch({ page: 'vault', vaultFailure: null }),
    toProvider: () => patch({ page: 'provider', connect: { phase: 'idle' } }),
    // Choosing a provider no longer navigates: the page it was on is the page
    // that connects. It must still clear what the previous provider left, or a
    // change renders the new provider's name over the old one's failure card
    // and `savedName` sends the next test to the wrong provider.
    selectProvider: (id) => {
      savedName = null
      patch({ provider: id, skipFailure: null, connect: { phase: 'idle' } })
    },
    async connect(input) {
      const c = card()
      const phase = store.get().connect.phase
      if (!c || phase === 'saving' || phase === 'testing') return
      const name = c.requires_name ? (input.name ?? '').trim() : c.id
      let saved = c.configured
      if (!c.configured || input.apiKey || input.baseUrl?.trim()) {
        patch({ connect: { phase: 'saving' } })
        const p: NewProvider = { name }
        if (c.requires_name) p.type = 'openai-compatible'
        if (input.apiKey) p.api_key = input.apiKey
        if (input.baseUrl?.trim()) p.base_url = input.baseUrl.trim()
        const r = await saveProvider(ports, p)
        if (!r.ok) {
          patch({ connect: { phase: 'failed', saved: false, stage: 'save', error: r.error, at: ports.clock.now() } })
          // A refused save may mean the vault closed; the steps then say so.
          void reload()
          return
        }
        saved = true
      }
      savedName = name
      const d = await setDefaultProvider(ports, name)
      if (!d.ok) { patch({ connect: { phase: 'failed', saved, stage: 'default', error: d.error, at: ports.clock.now() } }); return }
      patch({ connect: { phase: 'testing', saved } })
      await test()
    },
    test,
    /** Make one of the listed models the provider's default model, then read the step again. */
    async chooseModel(model: string): Promise<Result<unknown>> {
      const name = savedName ?? store.get().provider
      if (!name) return { ok: false, error: { kind: 'refused', message: 'No provider is chosen.' } }
      const r = await updateProvider(ports, name, { default_model: model })
      if (r.ok) await reload()
      return r
    },
    async finish() {
      // The optional repository step follows Connect. It never gates the
      // completion page, so this is a route, not a requirement.
      patch({ page: 'repository' })
      await reload()
      void loadRepos()
    },
    async addRepo(form) {
      if (store.get().repo.phase === 'adding') return
      patch({ repo: { phase: 'adding' } })
      const r = await createRepo(ports, wizardRepoBody(form))
      if (!r.ok) {
        patch({ repo: { phase: 'failed', stage: 'add', error: r.error, at: ports.clock.now() } })
        void loadRepos()
        return
      }
      patch({ repo: { phase: 'added', repo: r.value, check: { phase: 'checking' } } })
      void loadRepos()
      await runCheck(r.value)
    },
    checkRepo: async () => {
      const cur = store.get().repo
      if (cur.phase !== 'added') return
      // One check at a time: each spends the operator's GitHub rate budget.
      if (cur.check.phase === 'checking') return
      patch({ repo: { ...cur, check: { phase: 'checking' } } })
      await runCheck(cur.repo)
    },
    async replaceToken(token) {
      const cur = store.get().repo
      if (cur.phase !== 'added' || store.get().repo.phase === 'adding') return
      patch({ repo: { phase: 'adding' } })
      const a = addressParts(cur.repo)
      const r = await updateRepo(ports, cur.repo.id, repoChangeBody(cur.repo, { ...a, token }))
      if (!r.ok) {
        // The one stored before is still in place; the page says so.
        patch({ repo: { phase: 'failed', stage: 'replace', error: r.error, at: ports.clock.now() } })
        return
      }
      patch({ repo: { phase: 'added', repo: r.value, check: { phase: 'checking' } } })
      void loadRepos()
      await runCheck(r.value)
    },
    // The repository step's way on (Continue or Not now) is the optional
    // machine step; the machine step's way on is the completion page.
    skipRepo: () => patch({ page: 'machines' }),
    toDone: () => patch({ page: 'done' }),
    toMachines: () => patch({ page: 'machines' }),
    skipMachines: () => patch({ page: 'done' }),
    stageLocal: (allow) => patch({ localChoice: allow, localFailure: null }),
    async setLocalAllowed(allow) {
      if (store.get().localBusy) return
      patch({ localBusy: true, localFailure: null })
      const r = await setLocalExecution(ports, allow)
      if (!r.ok) {
        // A 409 means the choice was already recorded (elsewhere): flip to the
        // recorded state, which is what reload() reads.
        patch({ localBusy: false, localFailure: r.error })
        if (r.error.code === 'setup_recorded') await reload()
        return
      }
      patch({
        localBusy: false, localChoice: r.value.allow_localhost,
        localDefaultFailed: r.value.default_error === true,
        localDefault: r.value.default_machine,
      })
      await reload()
    },
    addAnother: () => patch({ repo: { phase: 'idle' } }),
    // From the completion page: open the step ready to register another. Reset
    // to `idle` so the form is reachable — the wizard may end with none, one or
    // several repositories, and a page stuck on its `added` card could not add
    // a second.
    toRepository: () => patch({ page: 'repository', repo: { phase: 'idle' } }),
    async recheck() {
      if (store.get().connect.phase === 'testing') return
      await reload()
      if (savedName ?? store.get().provider) await test()
    },
    enter: () => patch({ open: true }),
    async skip() {
      const name = store.get().provider
      if (name) {
        const d = await setDefaultProvider(ports, name)
        if (!d.ok) { patch({ skipFailure: d.error }); return }
      }
      patch({ open: true, skipFailure: null })
    },
  }
}
