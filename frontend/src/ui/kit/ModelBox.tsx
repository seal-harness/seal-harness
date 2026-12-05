import { useId, useRef, useState, type KeyboardEvent } from 'react'
import { GuessMark, guessMarkId } from '../session/GuessMark'
import type { ModelOption } from '../../core/sessions/choices'
import { enterChoice, firstModel, modelRows, providerHeading, type ModelFacts, type ModelRow } from '../../core/sessions/modelBox'
import { useListPlace } from './useListPlace'

const BARE = { border: 0, background: 'transparent', color: 'inherit', font: 'inherit', padding: 0, outline: 'none' } as const
const Down = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M3 6 L8 11 L13 6" /></svg>
)

type Pickable = Extract<ModelRow, { kind: 'pick' | 'typed' }>
const pickable = (r: ModelRow): r is Pickable => r.kind === 'pick' || r.kind === 'typed'

/**
 * The model chips: a Provider list (Default first, then the providers that
 * can be used), and a Model box for the chosen provider. Type any model
 * name, or pick one Seal knows from the list under it. ↑/↓ move, Enter
 * picks, Esc closes. Default means the default model, which the Provider
 * list names; a newly chosen provider starts on its default model. Leaving
 * the box keeps what was typed, as the old app's model box did.
 */
export function ModelBox({ facts, value, onChange, disabled, label = 'Model', markModel }: {
  facts: ModelFacts
  value: ModelOption | null
  onChange: (m: ModelOption | null) => void
  disabled?: boolean
  label?: string
  /** The "guessed" marking for the model half. A sibling of the control, never
   *  inside a label: a button in a label activates the labelled control. */
  markModel?: { marked: boolean; onClear: () => void }
}) {
  // A provider chosen that has no model yet to start on: the box waits for a typed name.
  const [waiting, setWaiting] = useState<string | null>(null)
  const provider = value?.provider ?? waiting ?? ''
  const shown = value?.model ?? ''
  const [draft, setDraft] = useState('')
  const [editing, setEditing] = useState(false)
  // The box shows the choice whenever it isn't being typed in.
  const text = editing ? draft : shown
  const [open, setOpen] = useState(false)
  const [active, setActive] = useState(-1)
  const input = useRef<HTMLInputElement>(null)
  const wrap = useRef<HTMLSpanElement>(null)
  const place = useListPlace(open, wrap)
  const listId = useId()

  const rows = provider === '' ? [] : modelRows(facts, provider, text, value)
  const picks = rows.filter(pickable)
  const providers = facts.providers.some((p) => p.name === provider) || provider === '' ? facts.providers : [...facts.providers, { name: provider, isDefault: false, defaultModel: null, readiness: null, readinessModels: null }]

  const pickProvider = (name: string) => {
    const m = name === '' ? null : firstModel(facts, name)
    setWaiting(name === '' || m ? null : name)
    setEditing(false)
    onChange(m)
  }
  const commit = (m: ModelOption | null) => {
    if (m) setWaiting(null)
    onChange(m)
    setEditing(false)
    setOpen(false)
    setActive(-1)
  }
  const leave = () => {
    if (editing) commit(enterChoice(provider, text, value))
    else setOpen(false)
  }

  const onKey = (e: KeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'ArrowDown') {
      e.preventDefault()
      setOpen(true)
      setActive((a) => Math.min(a + 1, picks.length - 1))
    } else if (e.key === 'ArrowUp') {
      e.preventDefault()
      setActive((a) => Math.max(a - 1, 0))
    } else if (e.key === 'Enter') {
      if (e.ctrlKey || e.metaKey) return
      e.preventDefault()
      const row = open ? picks[active] : undefined
      commit(row ? row.choice : editing ? enterChoice(provider, text, value) : value)
    } else if (e.key === 'Escape') {
      if (open) { e.preventDefault(); e.stopPropagation() }
      setOpen(false)
      setActive(-1)
    }
  }

  const activeRow = open ? picks[active] : undefined
  const optionId = (i: number) => `${listId}-${i}`
  const placeholder = provider === '' ? 'Default' : 'Type a model name'
  return (
    <>
      <span className="chip">
        <label style={{ display: 'inline-flex', alignItems: 'center', gap: 'inherit' }}>
          <span className="muted">Provider</span>
          <select aria-label="Provider" className="mono" style={{ ...BARE, appearance: 'none', maxWidth: 260 }} value={provider} disabled={disabled} onChange={(e) => pickProvider(e.target.value)}>
            <option value="">{facts.defaultText}</option>
            {providers.map((p) => <option key={p.name} value={p.name}>{providerHeading(p)}</option>)}
          </select>
          <Down />
        </label>
        {markModel && <GuessMark field="model" marked={markModel.marked} onClear={markModel.onClear} />}
      </span>
      <span ref={wrap} className="chip" style={{ position: 'relative' }}>
        <span className="muted">{label}</span>
        <input
          ref={input}
          type="text"
          role="combobox"
          aria-label={label}
          aria-describedby={markModel?.marked ? guessMarkId('model') : undefined}
          aria-expanded={open}
          aria-controls={listId}
          aria-autocomplete="list"
          aria-activedescendant={activeRow ? optionId(picks.indexOf(activeRow)) : undefined}
          className="mono"
          style={{ ...BARE, width: Math.min(Math.max((text || placeholder).length, 8), 40) + 'ch' }}
          autoComplete="off"
          spellCheck={false}
          placeholder={placeholder}
          value={text}
          disabled={disabled || provider === ''}
          onChange={(e) => { setDraft(e.target.value); setEditing(true); setOpen(true); setActive(-1) }}
          onFocus={() => { setOpen(true); input.current?.select() }}
          onClick={() => setOpen(true)}
          onBlur={leave}
          onKeyDown={onKey}
        />
        {open && place && rows.length > 0 && (
          <div id={listId} role="listbox" aria-label={`${label}s`} className="model-box-list" style={place}>
            {rows.map((r, i) => {
              if (r.kind === 'heading') return <div key={`h${i}`} role="presentation" className="model-box-heading">{r.text}</div>
              if (r.kind === 'loading') return <div key={`l${i}`} role="option" aria-disabled="true" aria-selected={false} className="model-box-heading">{r.text}</div>
              const n = picks.indexOf(r)
              const chosen = value !== null && value.provider === r.choice.provider && value.model === r.choice.model
              return (
                <div
                  key={`o${i}`}
                  id={optionId(n)}
                  role="option"
                  tabIndex={-1}
                  aria-selected={chosen}
                  className={n === active ? 'model-box-option is-active' : 'model-box-option'}
                  onMouseDown={(e) => { e.preventDefault(); commit(r.choice) }}
                  onMouseEnter={() => setActive(n)}
                >
                  <span className="mono">{r.text}</span>
                  {r.kind === 'pick' && r.note === 'default' && <>{' '}<span className="pill">default</span></>}
                </div>
              )
            })}
          </div>
        )}
      </span>
    </>
  )
}
