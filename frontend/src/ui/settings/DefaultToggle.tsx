import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Result } from '../../core/api/client'
import type { Provider } from '../../core/api/providers'
import { useStore } from '../bind/core'

/**
 * "Use this provider for new sessions" is its own action with its own
 * result, never part of Save. It can only be turned on: choosing another
 * provider is how it moves, so Seal always has a provider for new sessions.
 */
export function DefaultToggle({ provider, onMake }: { provider: Provider; onMake: () => Promise<Result<unknown>> }) {
  const [make] = useState(() => createAction(onMake))
  const state = useStore(make)
  return (
    <div className="col-4">
      <label className="check">
        <input type="checkbox" checked={provider.isDefault} disabled={provider.isDefault || state.phase === 'pending'} aria-describedby="prDefHint"
          onChange={() => void make.start(undefined)} />
        Use this provider for new sessions
      </label>
      <span className="hint" id="prDefHint" role="status">
        {state.phase === 'pending' ? 'Changing…'
          : state.phase === 'refused' || state.phase === 'failed' ? `Not changed: ${state.error.message}`
          : state.phase === 'unknown' ? 'No answer from Seal, so it is not known whether this changed. The list was loaded again.'
          : provider.isDefault ? 'New sessions use this provider. To change that, tick this box on another provider.' : ''}
      </span>
    </div>
  )
}
