import { useId, useRef, useState, type KeyboardEvent } from 'react'
import { branchPlaceholder, branchRows, type BranchList, type BranchRow } from '../../core/sessions/branches'
import { useListPlace } from './useListPlace'

const BARE = { border: 0, background: 'transparent', color: 'inherit', font: 'inherit', padding: 0, outline: 'none' } as const

type Pickable = Extract<BranchRow, { kind: 'default' | 'branch' | 'typed' }>
const pickable = (r: BranchRow): r is Pickable => r.kind === 'default' || r.kind === 'branch' || r.kind === 'typed'
const nameOf = (r: Pickable): string => (r.kind === 'default' ? '' : r.name)

const Down = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M3 6 L8 11 L13 6" /></svg>
)

/**
 * The branch chip: pick the default branch or one of the repository's
 * branches from the list that opens on click or focus, or type any name.
 * The list shows how loading went but never stops the typing. ↑/↓ move,
 * Enter picks, Esc closes. An empty value is the default branch.
 */
export function BranchBox({ list, value, onChange, disabled }: {
  list: BranchList
  value: string
  onChange: (name: string) => void
  disabled?: boolean
}) {
  const [editing, setEditing] = useState(false)
  const [open, setOpen] = useState(false)
  const [active, setActive] = useState(-1)
  const input = useRef<HTMLInputElement>(null)
  const wrap = useRef<HTMLSpanElement>(null)
  const place = useListPlace(open, wrap, 260)
  const listId = useId()
  const placeholder = branchPlaceholder(list)

  // The value follows the typing, so only a box that isn't being typed in counts as showing the choice.
  const rows = branchRows(list, value, editing ? '' : value)
  const picks = rows.filter(pickable)

  const close = () => { setEditing(false); setOpen(false); setActive(-1) }
  const pick = (name: string) => { onChange(name); close() }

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
      if (row) pick(nameOf(row))
      else close()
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
      <span className="muted">Branch</span>
      <input
        ref={input}
        type="text"
        role="combobox"
        aria-label="Branch"
        aria-expanded={open}
        aria-controls={listId}
        aria-autocomplete="list"
        aria-activedescendant={activeRow ? optionId(picks.indexOf(activeRow)) : undefined}
        aria-busy={list.phase === 'loading'}
        className="mono"
        style={{ ...BARE, width: Math.min(Math.max((value || placeholder).length, 7), 32) + 'ch' }}
        autoComplete="off"
        spellCheck={false}
        placeholder={placeholder}
        value={value}
        readOnly={disabled}
        onChange={(e) => { setEditing(true); setOpen(true); setActive(-1); onChange(e.target.value) }}
        onFocus={() => { if (!disabled) { setOpen(true); input.current?.select() } }}
        onClick={() => { if (!disabled) setOpen(true) }}
        onBlur={close}
        onKeyDown={onKey}
      />
      <button
        type="button"
        className="repo-box-chevron"
        aria-label="Show branches"
        tabIndex={-1}
        disabled={disabled}
        onMouseDown={(e) => { e.preventDefault(); input.current?.focus(); setOpen(true) }}
      >
        <Down />
      </button>
      {open && place && (
        <div id={listId} role="listbox" aria-label="Branches" className="model-box-list" style={place}>
          {rows.map((r, i) => {
            if (r.kind === 'heading') return <div key={`h${i}`} role="presentation" className="model-box-heading">{r.text}</div>
            if (r.kind === 'note') return <div key={`n${i}`} role="option" aria-disabled="true" aria-selected={false} className="model-box-heading">{r.text}</div>
            const n = picks.indexOf(r)
            return (
              <div
                key={`o${i}`}
                id={optionId(n)}
                role="option"
                tabIndex={-1}
                aria-selected={nameOf(r) === value.trim()}
                className={n === active ? 'model-box-option is-active' : 'model-box-option'}
                onMouseDown={(e) => { e.preventDefault(); pick(nameOf(r)) }}
                onMouseEnter={() => setActive(n)}
              >
                <span className={r.kind === 'default' ? undefined : 'mono'}>{r.text}</span>
              </div>
            )
          })}
        </div>
      )}
    </span>
  )
}
