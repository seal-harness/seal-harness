import { useEffect, useState } from 'react'
import { listProviders } from '../../core/api/providers'
import { listProviderModels } from '../../core/api/sessions'
import { createResource } from '../../core/resources/resource'
import { followChanges } from '../../core/settings/live'
import { modelOptions, type ModelOption } from '../../core/sessions/choices'
import { modelCommand } from '../../core/sessions/model'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'

const Down = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M3 6 L8 11 L13 6" /></svg>
)
const BARE = { border: 0, background: 'transparent', color: 'inherit', font: 'inherit', padding: 0, appearance: 'none', maxWidth: 220 } as const

/**
 * The model a session uses, to change for its next turns: a provider, then
 * one of its models. Offers every model of a provider that is set up, and the current one even when no provider
 * lists it. Only models whose names can be passed on are offered. The
 * lists are read again when the providers change, and after a reconnect.
 */
export function ModelPicker({ current, onPick, disabled = false, title }: {
  current: ModelOption | null
  onPick: (m: ModelOption) => void
  disabled?: boolean
  title?: string
}) {
  const ports = usePorts()
  const [modelsRes] = useState(() => createResource(() => listProviderModels(ports)))
  const [providersRes] = useState(() => createResource(() => listProviders(ports)))
  const live = useLive()
  useEffect(() => {
    const offA = followChanges(live, 'providers', modelsRes.reload)
    const offB = followChanges(live, 'providers', providersRes.reload)
    return () => { offA(); offB() }
  }, [live, modelsRes, providersRes])
  const listed = modelOptions(useStore(modelsRes).data ?? [], useStore(providersRes).data ?? [])
  const all = current && !listed.some((m) => m.provider === current.provider && m.model === current.model) ? [current, ...listed] : listed
  const options = all.filter((m) => modelCommand(m.provider, m.model) !== null)
  if (!current || options.length === 0) return null
  return <ModelSelects options={options} current={current} onPick={onPick} disabled={disabled} title={title} />
}

/**
 * The provider, then the model, in two lists; the model list holds only the
 * chosen provider's models. A provider change picks that provider's first
 * model, which is its default when it has one.
 */
export function ModelSelects({ options, current, onPick, disabled = false, title }: {
  options: readonly ModelOption[]
  current: ModelOption
  onPick: (m: ModelOption) => void
  disabled?: boolean
  title?: string
}) {
  const providers = [...new Set(options.map((m) => m.provider))]
  const models = options.filter((m) => m.provider === current.provider)
  return (
    <>
      <label className="chip" title={title}>
        <span className="muted">Provider</span>
        <select aria-label="Provider" className="mono" style={BARE} value={current.provider} disabled={disabled}
          onChange={(e) => { const m = options.find((o) => o.provider === e.target.value); if (m) onPick(m) }}>
          {providers.map((p) => <option key={p} value={p}>{p}</option>)}
        </select>
        <Down />
      </label>
      <label className="chip" title={title}>
        <span className="muted">Model</span>
        <select aria-label="Model" className="mono" style={BARE} value={current.model} disabled={disabled}
          onChange={(e) => onPick({ provider: current.provider, model: e.target.value })}>
          {models.map((m) => <option key={m.model} value={m.model}>{m.model}</option>)}
        </select>
        <Down />
      </label>
    </>
  )
}
