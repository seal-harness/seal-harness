import type { Result } from '../api/client'
import {
  createProvider, listProviders, removeProvider, setDefaultProvider, testProvider, updateProvider,
  type NewProvider, type Provider, type ProviderChange, type ProviderTest,
} from '../api/providers'
import { reopenVault } from '../api/setup'
import type { Ports } from '../ports'
import { createItemList } from './list'
import { createSelection } from './selection'

const NAMES: Record<string, string> = {
  anthropic: 'Anthropic',
  openai: 'OpenAI',
  ollama: 'Ollama (local)',
  'ollama-cloud': 'Ollama Cloud',
  openrouter: 'OpenRouter',
  'openai-compatible': 'OpenAI-compatible',
}

const CUSTOM = 'openai-compatible'

/** The Add form's value for "Ollama (another machine)". Form-only: the body carries type: 'ollama'. */
export const OLLAMA_INSTANCE = 'ollama-instance'

/** The name to show. A custom OpenAI-compatible provider is shown by the name it was given. */
export const providerLabel = (p: { name: string }): string => NAMES[p.name] ?? p.name

/**
 * A provider given its own name: the generic kind, or an Ollama instance
 * (type 'ollama' with a name that is not the built-in's).
 */
const isCustom = (p: Provider) =>
  (p.type === CUSTOM && p.name !== CUSTOM) || (p.type === 'ollama' && p.name !== 'ollama')

/**
 * Set up: a key or sign-in is stored, none is needed, or the vault is locked
 * (so a key may well be there). A custom provider exists only once set up.
 */
export const isSetUp = (p: Provider): boolean => p.auth !== 'none' || isCustom(p)

export type Tone = 'ok' | 'warn' | 'bad' | 'plain'

/** The short state shown next to a provider. It never claims a key works: only a test can say that. */
export function providerPill(p: Provider): { text: string; tone: Tone } | null {
  if (p.auth === 'vault-locked') return { text: 'Vault locked', tone: 'bad' }
  switch (p.readiness) {
    case 'not-installed': return { text: 'Not installed', tone: 'warn' }
    case 'not-running': return { text: 'Not running', tone: 'warn' }
    case 'no-models': return { text: 'No models', tone: 'warn' }
    case 'no-fitting-model': return { text: 'No model fits', tone: 'warn' }
    case 'ready': return { text: 'Running', tone: 'ok' }
    case 'unknown': return { text: 'Status unknown', tone: 'warn' }
    default: break
  }
  switch (p.auth) {
    case 'api-key': return { text: 'Key saved', tone: 'plain' }
    case 'oauth': return { text: 'Signed in', tone: 'plain' }
    case 'keyless': return { text: 'No key needed', tone: 'plain' }
    default: return isCustom(p) ? { text: 'No key saved', tone: 'plain' } : null
  }
}

/** The fixed sentence for each cause a provider test can fail with. */
const TEST_FAILURES: Record<string, string> = {
  'provider-key-rejected': 'The provider rejected the API key. Type the key again and save it.',
  'provider-rate-limited': 'The provider is rate limiting this key. Wait a moment, then test again.',
  'provider-error': 'The provider returned an error.',
  'unusable-response': 'The answer was unusable.',
  'provider-unreachable': 'The provider could not be reached. Check the address.',
  'provider-timeout': 'The provider did not answer in time.',
  'provider-unresolved': "Seal could not use this provider's saved settings.",
}

/** Why a provider test failed, worded only from the gateway's cause code. */
export const testFailureSentence = (cause: string | null): string =>
  (cause !== null && Object.prototype.hasOwnProperty.call(TEST_FAILURES, cause) ? TEST_FAILURES[cause] : undefined) ?? 'The provider did not pass the test.'

/** The second line of a list row. */
export function providerMeta(p: Provider): string {
  if (!isSetUp(p)) return p.requiresBaseUrl ? 'Needs an address and an API key' : 'Needs an API key'
  switch (p.readiness) {
    case 'not-installed': return 'Ollama is not installed on this machine'
    case 'not-running': return 'No answer from Ollama on this machine'
    case 'no-models': return 'Ollama has no models yet'
    case 'no-fitting-model': return 'No model fits this machine'
    default: return p.defaultModel ?? ''
  }
}

/** Set-up providers first, the default at the top; then the ones that are not set up. */
export function splitProviders(all: readonly Provider[]): { setUp: Provider[]; notSetUp: Provider[] } {
  const setUp = all.filter(isSetUp).sort((a, b) => Number(b.isDefault) - Number(a.isDefault))
  return { setUp, notSetUp: all.filter((p) => !isSetUp(p)) }
}

/** The kinds the Add form offers: built-ins not set up yet that take a key, and the generic kind. */
export function offerable(all: readonly Provider[]): string[] {
  const builtIns = all.filter((p) => !isSetUp(p) && p.name !== CUSTOM && p.auth === 'none').map((p) => p.name)
  return [...builtIns.filter((n) => n !== 'ollama'), OLLAMA_INSTANCE, CUSTOM]
}

/** Seal's rule for the name of a custom provider; the reserved words are its route words and built-in names. */
const NAME_RE = /^[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?$/
const RESERVED = new Set(['all', 'default', ...Object.keys(NAMES)])
const LOCAL = /^http:\/\/(localhost|127\.0\.0\.1|\[::1\])(:\d+)?(\/|$)/

/** Why an address can't be used, or null. Any http or https address with a host is accepted, as Seal does. */
export function addressProblem(address: string): string | null {
  return /^https?:\/\/[^\s/]+/.test(address.trim()) ? null : 'Use an address that starts with https:// or http://.'
}

/** A warning for plain http to another machine: the key and every prompt cross the network unencrypted. */
export function addressWarning(address: string): string | null {
  const a = address.trim()
  if (!/^http:\/\/[^\s/]+/.test(a) || LOCAL.test(a)) return null
  return 'This address is plain http on another machine, so the key and everything sent to the model cross the network unencrypted. Use it only on a network you trust.'
}

export type NewProviderForm = { type: string; name: string; address: string; key: string; model: string }

export const emptyNewProvider = (type = CUSTOM): NewProviderForm => ({ type, name: '', address: '', key: '', model: '' })

/** Why the Add form can't be sent yet, or null. A key made only of spaces counts as no key. */
export function newProviderProblem(f: NewProviderForm, all: readonly Provider[]): string | null {
  if (!offerable(all).includes(f.type)) return 'Choose a provider.'
  const key = f.key.trim()
  if (f.type !== CUSTOM && f.type !== OLLAMA_INSTANCE) return key ? null : 'Add the API key.'
  const name = f.name.trim()
  if (!name || !f.address.trim() || !f.model.trim()) return 'Add a name, an address and a model.'
  if (!NAME_RE.test(name) || name.includes('--')) return 'A name uses 1 to 32 lowercase letters, digits and single dashes, and starts and ends with a letter or digit.'
  if (RESERVED.has(name)) return `${name} is a name Seal uses itself. Choose another.`
  if (all.some((p) => p.name === name)) return `A provider called ${name} already exists.`
  return addressProblem(f.address)
}

/** The request body for a new provider. The key is trimmed and left out when empty. */
export function newProviderBody(f: NewProviderForm): NewProvider {
  const key = f.key.trim()
  const model = f.model.trim()
  if (f.type === OLLAMA_INSTANCE)
    return { name: f.name.trim(), type: 'ollama', base_url: f.address.trim(), default_model: model, ...(key ? { api_key: key } : {}) }
  if (f.type !== CUSTOM) return { name: f.type, ...(key ? { api_key: key } : {}), ...(model ? { default_model: model } : {}) }
  return { name: f.name.trim(), type: CUSTOM, base_url: f.address.trim(), default_model: model, ...(key ? { api_key: key } : {}) }
}

/** What the editor of one provider holds. The key field starts empty and is never filled from Seal. */
export type ProviderForm = { key: string; address: string; defaultModel: string; models: string[] }

export const formOf = (p: Provider): ProviderForm => ({ key: '', address: p.baseUrl ?? '', defaultModel: p.defaultModel ?? '', models: [...p.models] })

/** Whether this provider has an address to edit: the generic kind, Ollama, which may run elsewhere, and Anthropic, which may go through a proxy. */
export const hasAddress = (p: Provider): boolean => p.requiresBaseUrl || p.name === 'ollama' || p.name === 'anthropic'

/** A built-in's address can be emptied, which sends it back to its default; the generic kind always needs one. */
const addressCleared = (p: Provider, f: ProviderForm): boolean => hasAddress(p) && !p.requiresBaseUrl && !f.address.trim() && (p.baseUrl ?? '') !== ''

/** Only what changed; a key only when one was typed. */
export function changeOf(p: Provider, f: ProviderForm): ProviderChange {
  const c: ProviderChange = {}
  const key = f.key.trim()
  if (key) c.api_key = key
  if (hasAddress(p) && f.address.trim() && f.address.trim() !== (p.baseUrl ?? '')) c.base_url = f.address.trim()
  else if (addressCleared(p, f)) c.base_url = ''
  if (f.defaultModel.trim() && f.defaultModel.trim() !== (p.defaultModel ?? '')) c.default_model = f.defaultModel.trim()
  if (f.models.join('\n') !== p.models.join('\n')) c.models = f.models
  return c
}

/** A test checks the saved key at the saved address; a save that changes neither leaves its result true. */
export const testStillHolds = (c: ProviderChange): boolean => c.api_key === undefined && c.base_url === undefined

type Phase = 'idle' | 'pending' | 'done' | 'refused' | 'failed' | 'unknown'

/**
 * What the editor's status line shows: the save, the test, or a hint. The
 * most important current fact wins: a save under way, then a test under way
 * or failed (a failed test outranks Saved), then whichever was pressed last.
 */
export function editorStatus(s: { saving: Phase; testing: Phase; testFailed: boolean; last: 'save' | 'test'; changed: boolean }): 'save' | 'test' | 'hint' {
  if (s.saving === 'pending' || s.saving === 'unknown') return 'save'
  if (s.testing === 'pending' || s.testFailed) return 'test'
  if (s.last === 'save' && s.saving === 'done' && !s.changed) return 'save'
  return s.testing === 'idle' ? 'hint' : 'test'
}

/** Why the editor can't save, or null. */
export function changeProblem(p: Provider, f: ProviderForm): string | null {
  if (f.key && !f.key.trim()) return 'The key is only spaces.'
  // An Ollama instance's address is required: clearing it must refuse, not
  // silently do nothing. Scoped to the instance kind — the generic
  // OpenAI-compatible behaviour is frozen (Constraint 6).
  if (p.type === 'ollama' && p.name !== 'ollama' && !f.address.trim()) return addressProblem(f.address)
  if (hasAddress(p) && f.address.trim() && f.address.trim() !== (p.baseUrl ?? '')) return addressProblem(f.address)
  return null
}

/**
 * The model names in what was typed: several can be typed or pasted at once,
 * split by commas, spaces or new lines (a model name never holds any of them).
 */
export function typedModels(typed: string): string[] {
  const out: string[] = []
  for (const m of typed.split(/[,\s]+/)) if (m && !out.includes(m)) out.push(m)
  return out
}

/** The list with each typed model added once; empty names and ones already there are skipped. */
export function addModel(models: readonly string[], typed: string): string[] {
  const out = [...models]
  for (const m of typedModels(typed)) if (!out.includes(m)) out.push(m)
  return out
}

/** Names to suggest for a model: the ones used often first, then the ones the provider listed, once each. */
export function modelSuggestions(often: readonly string[], listed: readonly string[]): string[] {
  const out = [...often]
  for (const m of listed) if (!out.includes(m)) out.push(m)
  return out
}

const refused = (message: string): Result<never> => ({ ok: false, error: { kind: 'refused', message } })

/** The Providers page. A key typed here passes through `create` or `save` once and is never kept. */
export function createProvidersPage(ports: Ports) {
  const list = createItemList(() => listProviders(ports), (p: Provider) => p.name)
  const selection = createSelection(ports.tabStore, 'providers')
  const find = (name: string) => (list.get().data ?? []).find((p) => p.name === name)
  const reloadUnlessRefused = async (r: Result<unknown>) => {
    if (r.ok || r.error.kind === 'unknown') await list.reload()
  }
  return {
    list,
    selection,
    async create(f: NewProviderForm): Promise<Result<Provider>> {
      const problem = newProviderProblem(f, list.get().data ?? [])
      if (problem) return refused(problem)
      const r = await createProvider(ports, newProviderBody(f))
      await reloadUnlessRefused(r)
      if (r.ok) selection.choose({ kind: 'item', id: r.value.name })
      return r
    },
    async save(name: string, f: ProviderForm): Promise<Result<Provider>> {
      const p = find(name)
      if (!p) return refused('This provider is no longer in the list.')
      const problem = changeProblem(p, f)
      if (problem) return refused(problem)
      const r = await updateProvider(ports, name, changeOf(p, f))
      if (r.ok) list.put(r.value)
      else if (r.error.kind === 'unknown') await list.reload()
      return r
    },
    /** Tests the key Seal has stored, never one typed in the form. */
    test: (name: string): Promise<Result<ProviderTest>> => testProvider(ports, name),
    async makeDefault(name: string): Promise<Result<unknown>> {
      const r = await setDefaultProvider(ports, name)
      await reloadUnlessRefused(r)
      return r
    },
    /** Ollama is always there: removing it forgets its saved address and models, and it stays open. */
    async reset(name: string): Promise<Result<null>> {
      const r = await removeProvider(ports, name)
      await reloadUnlessRefused(r)
      return r
    },
    async remove(name: string): Promise<Result<null>> {
      const r = await removeProvider(ports, name)
      await reloadUnlessRefused(r)
      if (r.ok) selection.choose({ kind: 'none' })
      return r
    },
    async reopenVault(): Promise<Result<unknown>> {
      const r = await reopenVault(ports)
      await list.reload()
      return r
    },
  }
}

export type ProvidersPage = ReturnType<typeof createProvidersPage>
