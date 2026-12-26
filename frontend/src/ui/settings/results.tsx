import { nextStep, type ActionState } from '../../core/actions/runner'
import { Check, Cross, Warn } from './icons'

const CARD = { maxWidth: 640 }

/** A time of day as HH:MM in this browser's time zone. */
export function clockTime(ms: number): string {
  const d = new Date(ms)
  return `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`
}

/** What to try next; `again` names the step that repeats it, e.g. "save again" or "press Add machine again". */
const saveStep = (again: string) => ({
  'change': `Change what the message above points at, then ${again}.`,
  'again': `${again.charAt(0).toUpperCase()}${again.slice(1)}. A short interruption on the server is the usual cause.`,
  'reopen-vault': `Reopen the vault, then ${again}.`,
  'fix-settings-file': `Fix the settings file on the machine Seal runs on, then ${again}.`,
}) as const

/**
 * The failure card between the form and the action bar when a save was
 * refused or failed. `revert` false: the form has no Revert to point at.
 * `edited` false: nothing was typed, so there are no edits to keep.
 * `again` names the repeat when the button isn't a Save.
 */
export function SaveFailed({ state, at, title = 'Your changes were not saved', revert = true, edited = true, again = 'save again' }: {
  state: ActionState
  at: number
  title?: string
  revert?: boolean
  edited?: boolean
  again?: string
}) {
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
          <p>{state.error.message}{edited ? ' Your edits are still in the form above.' : ''}</p>
          <p className="t-label">What to try</p>
          <ol>
            <li>{saveStep(again)[nextStep(state) ?? 'again']}</li>
            {revert ? <li>Or press Revert to go back to the saved version.</li> : null}
          </ol>
        </div>
      </div>
    </div>
  )
}

/** The one-line save result in the action bar: saved, saving, or not known. */
export function SaveStatus({ state, at, what }: { state: ActionState; at: number; what: string }) {
  if (state.phase === 'pending') return <span className="result is-working"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Saving…</span>
  if (state.phase === 'done') return <span className="result"><Check />Saved {clockTime(at)}</span>
  if (state.phase === 'unknown') {
    return (
      <span className="row warn"><Warn /><span>No answer from Seal, so it is not known whether {what} was saved. Your edits are still here and the list was loaded again.</span></span>
    )
  }
  return null
}
