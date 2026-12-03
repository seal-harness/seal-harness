import type { Readiness } from '../api/setup'
import type { ProviderModels } from '../api/sessions'
import type { ModelOption } from './choices'

/**
 * The model box: a list of the providers, and a text box that takes any
 * model name with a list of the chosen provider's models under it, filtered
 * by what is typed. Used where a person picks the model a session starts on.
 */

/** What the box needs to know about a provider. */
export type ProviderFacts = {
  name: string
  isDefault: boolean
  defaultModel: string | null
  readiness: Readiness | null
  readinessModels: number | null
}

export type ModelFacts = {
  /** The providers that can be used now, in the order to show them. */
  providers: readonly ProviderFacts[]
  /** The models Seal knows for those providers. */
  options: readonly ModelOption[]
  /** Model names typed before, most recent first. */
  typedBefore: readonly string[]
  /** What an empty box means, e.g. "Default (llama3.2 · ollama)". */
  defaultText: string
  /** The providers or their models are still being read. */
  loading?: boolean
}

export type ModelRow =
  | { kind: 'heading'; text: string }
  | { kind: 'pick'; choice: ModelOption; text: string; note: 'default' | null }
  | { kind: 'typed'; choice: ModelOption; text: string }
  | { kind: 'loading'; text: string }

export const choiceLabel = (m: ModelOption): string => `${m.model} · ${m.provider}`

/** Ollama's state as the old app named it; nothing for a provider that has none, or before Seal looked. */
export function readinessLabel(r: Readiness | null, models: number | null): string {
  switch (r) {
    case 'unknown': return 'Status Unknown'
    case 'not-installed': return 'Ollama Not Found'
    case 'not-running': return 'Not Running'
    case 'no-models': return 'No Models Pulled'
    case 'no-fitting-model': return 'May Not Fit in RAM'
    case 'ready': return models === null ? 'Ready' : models === 1 ? 'Ready · 1 Model' : `Ready · ${models} Models`
    case 'cloud': return 'Cloud'
    default: return ''
  }
}

/** A provider as the Provider list names it: its name, whether it is the default, and Ollama's state. */
export function providerHeading(p: ProviderFacts): string {
  const r = readinessLabel(p.readiness, p.readinessModels)
  return `${p.name}${p.isDefault ? ' (default)' : ''}${r ? ` (${r})` : ''}`
}

/**
 * The providers a session can be started on: set up, and not an Ollama
 * that isn't installed (every other state is one command away from
 * working, so it stays). The default comes first.
 */
export function usableProviders(models: readonly ProviderModels[], facts: readonly ProviderFacts[]): ProviderFacts[] {
  const out: ProviderFacts[] = []
  for (const m of models) {
    if (!m.configured) continue
    const f = facts.find((x) => x.name === m.name) ?? { name: m.name, isDefault: false, defaultModel: null, readiness: null, readinessModels: null }
    if (f.readiness === 'not-installed') continue
    out.push(f)
  }
  return out.sort((a, b) => Number(b.isDefault) - Number(a.isDefault))
}

const same = (a: ModelOption, b: ModelOption) => a.provider === b.provider && a.model === b.model

/**
 * The list under the model box, for the chosen provider only. While the box
 * is empty or still shows the current model, all of that provider's models,
 * then the names typed before. Once something is typed, the typed name
 * (unless the provider lists it), then the models that contain it. While the
 * lists load, a last row says so.
 */
export function modelRows(f: ModelFacts, provider: string, query: string, current: ModelOption | null): ModelRow[] {
  const q = query.trim()
  const all = q === '' || (current !== null && current.provider === provider && query === current.model)
  const lower = q.toLowerCase()
  const matches = (m: ModelOption) => all || m.model.toLowerCase().includes(lower)
  const own = f.options.filter((o) => o.provider === provider)
  const rows: ModelRow[] = []
  if (!all && !own.some((o) => o.model === q)) rows.push({ kind: 'typed', choice: { provider, model: q }, text: `Use "${q}"` })
  const p = f.providers.find((x) => x.name === provider)
  for (const o of own.filter(matches)) rows.push({ kind: 'pick', choice: o, text: o.model, note: o.model === p?.defaultModel ? 'default' : null })
  const before = f.typedBefore
    .map((model) => ({ provider, model }))
    .filter((o) => !f.options.some((x) => same(x, o)) && matches(o))
  if (before.length > 0) {
    rows.push({ kind: 'heading', text: 'Typed before' })
    for (const o of before) rows.push({ kind: 'pick', choice: o, text: o.model, note: null })
  }
  if (f.loading) rows.push({ kind: 'loading', text: 'Loading models…' })
  return rows
}

/** What Enter (or leaving the box) chooses: the typed name with the chosen provider; a blank box keeps the choice. */
export function enterChoice(provider: string, query: string, current: ModelOption | null): ModelOption | null {
  const q = query.trim()
  return q === '' ? current : { provider, model: q }
}

/** The model a newly chosen provider starts on: its default model, else the first it lists, else none. */
export function firstModel(f: Pick<ModelFacts, 'providers' | 'options'>, provider: string): ModelOption | null {
  const d = f.providers.find((p) => p.name === provider)?.defaultModel
  if (d) return { provider, model: d }
  return f.options.find((o) => o.provider === provider) ?? null
}

/**
 * What an empty box means: the chosen agent's own model, else the default
 * agent's, else the default provider's default model. With a repository,
 * the model its agent names comes first, when Seal can use it.
 */
export function defaultModelText(s: {
  repo?: boolean
  agentChosen: boolean
  agentModel: ModelOption | null
  defaultAgentModel: ModelOption | null
  providers: readonly ProviderFacts[]
}): string {
  if (s.agentChosen && s.agentModel) return `The agent's (${choiceLabel(s.agentModel)})`
  const p = s.providers.find((x) => x.isDefault)
  const fallback = s.defaultAgentModel ?? (p?.defaultModel ? { provider: p.name, model: p.defaultModel } : null)
  if (s.repo) return `The repository agent's, else ${fallback ? choiceLabel(fallback) : 'the default'}`
  return fallback ? `Default (${choiceLabel(fallback)})` : 'Default'
}

/** The model a session was last started with, while its provider can still be used; null means Default. */
export function restoredModel(last: { provider: string; model: string } | null, f: Pick<ModelFacts, 'providers'>): ModelOption | null {
  if (!last || last.provider === '' || last.model.trim() === '') return null
  return f.providers.some((p) => p.name === last.provider) ? { provider: last.provider, model: last.model.trim() } : null
}

/** A model that was typed, not one Seal listed: it is remembered for next time. */
export const isTyped = (m: ModelOption | null, f: Pick<ModelFacts, 'options'>): boolean =>
  m !== null && !f.options.some((o) => same(o, m))
