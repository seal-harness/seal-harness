import { useId, useState } from 'react'
import { checkSignalId, checkTelegramId } from '../../core/automation/people'
import { Check } from '../settings/icons'
import { FieldError } from './FieldError'

const FIXED = { position: 'fixed', zIndex: 10 } as const
const WIDE = { width: 600 }

/**
 * Adds one person to a channel's list in the form. Telegram people are
 * added by their numeric ID; Signal people by phone number or Signal UUID.
 */
export function AddPersonDialog({ kind, title, people, onAdd, onCancel }: {
  kind: string
  title: string
  people: readonly string[]
  onAdd: (sender: string) => void
  onCancel: () => void
}) {
  const id = useId()
  const [text, setText] = useState('')
  const telegram = kind === 'telegram'
  const checked = telegram ? checkTelegramId(text, people) : checkSignalId(text, people)
  const shownProblem = !checked.ok && text.trim() !== '' ? checked.problem : null
  const add = () => { if (checked.ok) onAdd(checked.value) }
  return (
    <div className="scrim" style={FIXED}>
      <div className="dialog" role="dialog" aria-modal="true" aria-labelledby={`${id}t`} style={WIDE} onKeyDown={(e) => { if (e.key === 'Escape') onCancel() }}>
        <div className="dialog-body" style={{ gap: 16 }}>
          <div className="col-4">
            <h2 id={`${id}t`} className="t-head">Add a person to {title}</h2>
            <p className="muted">{telegram
              ? 'Telegram identifies people by a number, because names can change. Ask the person for their Telegram ID.'
              : 'This person will be able to start and drive sessions.'}</p>
          </div>
          <div className="field">
            <label htmlFor={`${id}v`}>{telegram ? 'Their Telegram ID' : 'Phone number or Signal UUID'}</label>
            <input id={`${id}v`} className={shownProblem ? 'input mono is-bad' : 'input mono'} autoFocus autoComplete="off" spellCheck={false}
              type="text" inputMode={telegram ? 'numeric' : 'text'} placeholder={telegram ? 'Digits only' : '+44 7700 900188'}
              value={text} onChange={(e) => setText(e.target.value)} onKeyDown={(e) => { if (e.key === 'Enter') add() }}
              aria-invalid={shownProblem ? true : undefined} aria-describedby={`${id}m`} />
            {shownProblem ? <FieldError id={`${id}m`} text={shownProblem} />
              : checked.ok && !telegram ? <span className="result" id={`${id}m`}><Check />Valid: {checked.value}</span>
              : <span className="hint" id={`${id}m`}>{telegram ? 'Digits only.' : 'A number with the country code, such as +44 7700 900188 (spaces and dashes are sorted out for you), or their Signal UUID.'}</span>}
          </div>
        </div>
        <div className="dialog-actions">
          <span className="hint" style={{ marginRight: 'auto' }}>{shownProblem ? `Fix the ${telegram ? 'ID' : 'number or UUID'} to add this person.` : 'Takes effect when you save the channel.'}</span>
          <button type="button" className="btn" onClick={onCancel}>Cancel</button>
          <button type="button" className="btn btn-primary" disabled={!checked.ok} onClick={add}>{telegram ? 'Add by ID' : 'Add person'}</button>
        </div>
      </div>
    </div>
  )
}
