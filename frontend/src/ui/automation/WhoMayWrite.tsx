import type { ReactNode } from 'react'
import type { ChannelFields } from '../../core/automation/channels'
import { Warn } from '../settings/icons'
import { FieldError } from './FieldError'

/**
 * "Only these people" or "Anyone", always an explicit choice, with the
 * list of people. `anyone` is false when Seal can't switch the list off.
 */
export function WhoMayWrite({ f, anyone, problem, onChange, addButton }: {
  f: ChannelFields
  anyone: boolean
  problem?: string
  onChange: (patch: Partial<ChannelFields>) => void
  addButton: ReactNode
}) {
  return (
    <div className="field" role="radiogroup" aria-labelledby="chWho" aria-describedby={problem ? 'whoError' : anyone ? undefined : 'chWhoHint'}>
      <span className="field-label" id="chWho">Who may write</span>
      <div className="row-12">
        <label className={f.who === 'only' ? 'option grow is-selected' : 'option grow'}>
          <input type="radio" name="who" checked={f.who === 'only'} onChange={() => onChange({ who: 'only' })} /><span className="strong">Only these people</span>
        </label>
        <label className={f.who === 'anyone' ? 'option grow is-selected' : 'option grow'}>
          <input type="radio" name="who" checked={f.who === 'anyone'} disabled={!anyone && f.who !== 'anyone'} onChange={() => onChange({ who: 'anyone' })} />
          <span className="strong">Anyone</span><span className="pill pill-warn"><Warn />Not protected</span>
        </label>
      </div>
      {problem ? <FieldError id="whoError" text={problem} /> : anyone ? null : <span className="hint" id="chWhoHint">Seal can't switch the list off for an existing channel.</span>}
      {f.who === 'only' ? (
        <div className="card" role="list" aria-label="People who may write">
          {f.people.map((p) => (
            <div key={p} className="card-row" role="listitem" style={{ padding: '8px 16px' }}>
              <span className="mono">{p}</span>
              <span className="push"><button type="button" className="btn btn-xs" aria-label={`Remove ${p}`} onClick={() => onChange({ people: f.people.filter((x) => x !== p) })}>Remove</button></span>
            </div>
          ))}
          <div className="card-row" style={{ padding: '8px 16px' }}>
            {addButton}
            <span className="hint">{f.people.length === 0 ? 'With nobody on the list, nobody may write.' : 'People on the list can start and drive sessions.'}</span>
          </div>
        </div>
      ) : <span className="hint">Anyone who finds the channel can start and drive sessions.</span>}
    </div>
  )
}
