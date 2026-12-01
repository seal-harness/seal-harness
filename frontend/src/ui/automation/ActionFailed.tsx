import { nextStep, type ActionState } from '../../core/actions/runner'
import { Cross } from '../settings/icons'
import { clockTime } from '../settings/results'

const CARD = { maxWidth: 640 }

const STEP = {
  'change': 'Check what the message above points at, then try again.',
  'again': 'Try again. A short interruption on the server is the usual cause.',
  'reopen-vault': 'Reopen the vault, then try again.',
  'fix-settings-file': 'Fix the settings file on the machine Seal runs on, then try again.',
} as const

/** The failure card above the action bar when an action other than Save was refused or failed. */
export function ActionFailed({ state, at, title }: { state: ActionState; at: number; title: string }) {
  if (state.phase !== 'refused' && state.phase !== 'failed') return null
  return (
    <div className="editor-result" role="alert">
      <div className="fail" style={CARD}>
        <div className="fail-head">
          <span className="mark mark-bad" role="img" aria-label="Failed"><Cross size={10} /></span>
          <span className="t-head">{title}</span>
          <span className="t-meta push">Tried at {clockTime(at)}</span>
        </div>
        <div className="fail-body">
          <p>{state.error.message} Nothing was changed.</p>
          <p className="t-label">What to try</p>
          <ol>
            <li>{STEP[nextStep(state) ?? 'again']}</li>
          </ol>
        </div>
      </div>
    </div>
  )
}
