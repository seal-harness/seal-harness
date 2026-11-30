import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Result } from '../../core/api/client'
import { useStore } from '../bind/core'
import { Cross } from './icons'

const CARD = { maxWidth: 640 }

/**
 * The vault is locked: Seal answered, nothing is lost, and stored keys can't
 * be read until it is reopened. Reopening is offered here; it may need the
 * hardware token the vault was made with.
 */
export function VaultLocked({ what, onReopen }: { what: string; onReopen: () => Promise<Result<unknown>> }) {
  const [reopen] = useState(() => createAction(onReopen))
  const state = useStore(reopen)
  return (
    <div className="fail" style={CARD} role="alert">
      <div className="fail-head">
        <span className="mark mark-bad" role="img" aria-label="Failed"><Cross size={10} /></span>
        <span className="t-head">The vault is locked</span>
      </div>
      <div className="fail-body">
        <span className="t-label">What this means</span>
        <span className="muted">Seal can't read stored keys and tokens until the vault is open again, so {what}. Anything that doesn't use the vault may keep working.</span>
        <span className="muted" style={{ marginTop: 8 }}>The vault exists and Seal answered. Nothing is lost, and this is not a connection problem.</span>
        <span className="t-label" style={{ marginTop: 8 }}>What to try</span>
        <ol>
          <li>Press Reopen the vault. If your vault key is a hardware token, plug it in first and touch it when it blinks.</li>
          <li>If reopening fails, reopen the vault from a terminal on the machine that runs Seal Harness.</li>
        </ol>
        {state.phase === 'refused' || state.phase === 'failed' || state.phase === 'unknown'
          ? <p className="bad" role="status">The vault was not reopened: {state.error.message}{state.error.hint ? ` ${state.error.hint}` : ''}</p>
          : null}
      </div>
      <div className="fail-actions">
        <button type="button" className="btn btn-sm btn-primary" disabled={state.phase === 'pending'} onClick={() => void reopen.start(undefined)}>
          {state.phase === 'pending' ? 'Reopening…' : 'Reopen the vault'}
        </button>
      </div>
    </div>
  )
}
