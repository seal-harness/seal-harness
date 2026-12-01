import { useEffect, useId, useRef, useState, type CSSProperties, type KeyboardEvent } from 'react'
import type { ModelOption } from '../../core/sessions/choices'
import { choiceLabel, enterChoice, modelRows, type ModelFacts, type ModelRow } from '../../core/sessions/modelBox'

const BARE = { border: 0, background: 'transparent', color: 'inherit', font: 'inherit', padding: 0, outline: 'none' } as const

type Pickable = Extract<ModelRow, { kind: 'default' | 'pick' | 'typed' }>
const pickable = (r: ModelRow): r is Pickable => r.kind === 'default' || r.kind === 'pick' || r.kind === 'typed'
const valueOf = (r: Pickable): ModelOption | null => (r.kind === 'default' ? null : r.choice)

/**
 * The model chip: type any model name, or pick one Seal knows from the list
 * under it, grouped by provider. ↑/↓ move, Enter picks, Esc closes. An empty
 * box means the default, which the placeholder names. Leaving the box keeps
 * what was typed, as the old app's model box did.
 */
export function ModelBox({ facts, value, onChange, disabled, label = 'Model' }: {
  facts: ModelFacts
  value: ModelOption | null
  onChange: (m: ModelOption | null) => void
  disabled?: boolean
  label?: string
}) {
  const shown = value ? choiceLabel(value) : ''
  const [draft, setDraft] = useState('')
  const [editing, setEditing] = useState(false)
  // The box shows the choice whenever it isn't being typed in.
  const text = editing ? draft : shown
  const [open, setOpen] = useState(false)
  const [active, setActive] = useState(-1)
  const [place, setPlace] = useState<CSSProperties | null>(null)
  const input = useRef<HTMLInputElement>(null)
  const wrap = useRef<HTMLSpanElement>(null)
  const listId = useId()

  const rows = modelRows(facts, text, value)
  const picks = rows.filter(pickable)

  useEffect(() => {
    if (!open) return
    const measure = () => {
      const r = wrap.current?.getBoundingClientRect()
      if (r) setPlace({ position: 'fixed', left: r.left, top: r.bottom + 4, minWidth: Math.max(r.width, 280) })
    }
    measure()
    window.addEventListener('scroll', measure, true)
    window.addEventListener('resize', measure)
    return () => { window.removeEventListener('scroll', measure, true); window.removeEventListener('resize', measure) }
  }, [open])

  const commit = (m: ModelOption | null) => {
    onChange(m)
    setEditing(false)
    setOpen(false)
    setActive(-1)
  }
  const leave = () => {
    if (editing) commit(enterChoice(facts, text, value))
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
      commit(row ? valueOf(row) : editing ? enterChoice(facts, text, value) : value)
    } else if (e.key === 'Escape') {
      if (open) { e.preventDefault(); e.stopPropagation() }
      setOpen(false)
      setActive(-1)
    }
  }

  const activeRow = open ? picks[active] : undefined
  const optionId = (i: number) => `${listId}-${i}`
  return (
    <span ref={wrap} className="chip" style={{ position: 'relative' }}>
      <span className="muted">{label}</span>
      <input
        ref={input}
        type="text"
        role="combobox"
        aria-label={label}
        aria-expanded={open}
        aria-controls={listId}
        aria-autocomplete="list"
        aria-activedescendant={activeRow ? optionId(picks.indexOf(activeRow)) : undefined}
        className="mono"
        style={{ ...BARE, width: Math.min(Math.max((text || facts.defaultText).length, 8), 40) + 'ch' }}
        autoComplete="off"
        spellCheck={false}
        placeholder={facts.defaultText}
        value={text}
        disabled={disabled}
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
            const chosen = r.kind === 'default' ? value === null : value !== null && choiceLabel(value) === r.text
            return (
              <div
                key={`o${i}`}
                id={optionId(n)}
                role="option"
                tabIndex={-1}
                aria-selected={chosen}
                className={n === active ? 'model-box-option is-active' : 'model-box-option'}
                onMouseDown={(e) => { e.preventDefault(); commit(valueOf(r)) }}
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
  )
}
