import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Result } from '../../core/api/client'
import type { Provider } from '../../core/api/providers'
import { useStore } from '../bind/core'

/**
 * "Use this provider for new sessions" is its own action with its own
 * result, never part of Save. Ticking it makes this provider the default;
 * unticking it clears the default, so new sessions have no provider until
 * one is chosen for them.
 */
export function DefaultToggle({ provider, onMake, onClear }: {
  provider: Provider
  onMake: () => Promise<Result<unknown>>
  onClear: () => Promise<Result<unknown>>
}) {
  const [change] = useState(() => createAction((on: boolean) => (on ? onMake() : onClear())))
  const state = useStore(change)
  return (
    <div className="col-4">
      <label className="check">
        <input type="checkbox" checked={provider.isDefault} disabled={state.phase === 'pending'} aria-describedby="prDefHint"
          onChange={(e) => void change.start(e.target.checked)} />
        Use this provider for new sessions
      </label>
      <span className="hint" id="prDefHint" role="status">
        {state.phase === 'pending' ? 'Changing…'
          : state.phase === 'refused' || state.phase === 'failed' ? `Not changed: ${state.error.message}`
          : state.phase === 'unknown' ? 'No answer from Seal, so it is not known whether this changed. The list was loaded again.'
          : provider.isDefault ? 'New sessions use this provider. Untick to have no default provider.'
          : state.phase === 'done' ? 'No provider is the default now. New sessions need one chosen for them.'
          : ''}
      </span>
    </div>
  )
}
