import type { ApiError, Result } from '../api/client'
import { saveProvider, setDefaultProvider, testProvider, type NewProvider } from '../api/providers'
import { createVault, getSetup, reopenVault, type ProviderCard, type SetupState, type SetupStep, type VaultSpec } from '../api/setup'
import type { Ports } from '../ports'
import { testFailureSentence } from '../settings/providers'
import { createStore, type Store } from '../store'

export type SetupPage = 'vault' | 'provider' | 'connect' | 'done'

/**
 * Why the vault wasn't made or opened. The server sends no codes, only fixed
 * sentences, so the two with their own advice are matched on those; anything
 * else keeps the general card with the server's own words.
 */
export type VaultFailure = {
  kind: 'needs-tool' | 'cannot-open' | 'needs-terminal' | 'other' | 'unknown'
  message: string
  hint?: string
  status?: number
  request: string
}

export type ConnectState =
  | { phase: 'idle' }
  | { phase: 'saving' }
  | { phase: 'testing'; saved: boolean }
  | { phase: 'connected'; saved: boolean; models: number | null }
  /** The test ran and did not pass; `message` is the provider's answer. */
  | { phase: 'test-failed'; saved: boolean; message: string }
  /** A request failed; `stage` says which, so nothing is claimed beyond it. */
  | { phase: 'failed'; saved: boolean; stage: 'save' | 'default' | 'test'; error: ApiError }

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
}

const NEEDS_TOOL = 'a required key-generation tool is not installed'
const NEEDS_TERMINAL = 'this vault backend needs an interactive terminal'
const CANNOT_OPEN = ['the vault file cannot be opened with the recorded key', 'the vault file could not be opened with the new key']

export function vaultFailure(error: ApiError, request: string): VaultFailure {
  const base = { message: error.message, request, ...(error.hint ? { hint: error.hint } : {}), ...(error.status ? { status: error.status } : {}) }
  if (error.kind === 'unknown') return { kind: 'unknown', ...base }
  if (error.message === NEEDS_TOOL) return { kind: 'needs-tool', ...base }
  if (error.message === NEEDS_TERMINAL) return { kind: 'needs-terminal', ...base }
  if (CANNOT_OPEN.some((m) => error.message.startsWith(m))) return { kind: 'cannot-open', ...base }
  return { kind: 'other', ...base }
}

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
  selectProvider(id: string): void
  toConnect(): void
  back(): void
  /** Save (when needed), make it the default, then test. The key is only passed through. */
  connect(input: ConnectInput): Promise<void>
  test(): Promise<void>
  finish(): Promise<void>
  enter(): void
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
    vaultBusy: false, vaultFailure: null, provider: null, connect: { phase: 'idle' },
  })
  const patch = (p: Partial<SetupFlowState>) => store.update((s) => ({ ...s, ...p }))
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
    if (!r.ok) { patch({ vaultBusy: false, vaultFailure: vaultFailure(r.error, request) }); return }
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
    patch({
      connect: !r.ok ? { phase: 'failed', saved, stage: 'test', error: r.error }
        : r.value.ok ? { phase: 'connected', saved, models: r.value.models }
        : { phase: 'test-failed', saved, message: testFailureSentence(r.value.cause) },
    })
    void reload()
  }

  return {
    get: store.get,
    subscribe: store.subscribe,
    reload,
    createVault: (spec) => runVault('POST /api/setup/vault', () => createVault(ports, spec)),
    reopenVault: () => runVault('POST /api/setup/vault/reopen', () => reopenVault(ports)),
    selectProvider: (id) => patch({ provider: id }),
    toConnect() {
      if (providerBlocked(card())) return
      savedName = null
      patch({ page: 'connect', connect: { phase: 'idle' } })
    },
    back: () => patch({ page: 'provider', connect: { phase: 'idle' } }),
    async connect(input) {
      const c = card()
      const phase = store.get().connect.phase
      if (!c || phase === 'saving' || phase === 'testing') return
      const name = c.requires_name ? (input.name ?? '').trim() : c.id
      let saved = c.configured
      if (!c.configured || input.apiKey) {
        patch({ connect: { phase: 'saving' } })
        const p: NewProvider = { name }
        if (c.requires_name) p.type = 'openai-compatible'
        if (input.apiKey) p.api_key = input.apiKey
        if (input.baseUrl?.trim()) p.base_url = input.baseUrl.trim()
        const r = await saveProvider(ports, p)
        if (!r.ok) { patch({ connect: { phase: 'failed', saved: false, stage: 'save', error: r.error } }); return }
        saved = true
      }
      savedName = name
      const d = await setDefaultProvider(ports, name)
      if (!d.ok) { patch({ connect: { phase: 'failed', saved, stage: 'default', error: d.error } }); return }
      patch({ connect: { phase: 'testing', saved } })
      await test()
    },
    test,
    async finish() {
      patch({ page: 'done' })
      await reload()
    },
    enter: () => patch({ open: true }),
  }
}
