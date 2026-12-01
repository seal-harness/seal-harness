import { useEffect, useState } from 'react'
import { listProviders } from '../../core/api/providers'
import { listProviderModels } from '../../core/api/sessions'
import { createResource } from '../../core/resources/resource'
import { followChanges } from '../../core/settings/live'
import { modelOptions, type ModelOption } from '../../core/sessions/choices'
import { modelCommand, sessionModelKey } from '../../core/sessions/model'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'

const Down = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M3 6 L8 11 L13 6" /></svg>
)
const BARE = { border: 0, background: 'transparent', color: 'inherit', font: 'inherit', padding: 0, appearance: 'none', maxWidth: 220 } as const

/**
 * The model a session uses, to change for its next turns. Offers every model
 * of a provider that is set up, and the current one even when no provider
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
  const key = (m: ModelOption) => sessionModelKey(m.provider, m.model)
  return (
    <label className="chip" title={title}>
      <span className="muted">Model</span>
      <select
        aria-label="Model"
        className="mono"
        style={BARE}
        value={key(current)}
        disabled={disabled}
        onChange={(e) => { const m = options.find((o) => key(o) === e.target.value); if (m) onPick(m) }}
      >
        {options.map((m) => <option key={key(m)} value={key(m)}>{m.model}</option>)}
      </select>
      <Down />
    </label>
  )
}
