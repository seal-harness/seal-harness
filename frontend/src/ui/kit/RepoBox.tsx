import { useId, useRef, useState, type KeyboardEvent } from 'react'
import { NO_REPOSITORY, repoLabel, repoRows, resolveRepo, type RepoFacts, type RepoRow } from '../../core/sessions/repo'
import { useListPlace } from './useListPlace'
import { GuessMark, guessMarkId } from '../session/GuessMark'

const BARE = { border: 0, background: 'transparent', color: 'inherit', font: 'inherit', padding: 0, outline: 'none' } as const

type Pickable = Extract<RepoRow, { kind: 'none' | 'registered' | 'history' | 'typed' }>
const pickable = (r: RepoRow): r is Pickable => r.kind === 'none' || r.kind === 'registered' || r.kind === 'history' || r.kind === 'typed'
const urlOf = (r: Pickable): string => (r.kind === 'none' ? '' : r.url)

const Down = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M3 6 L8 11 L13 6" /></svg>
)

/**
 * The repository chip: pick No repository, a repository from Settings by
 * its name, or one used before, from the list that opens on click or
 * focus; or type any git address. ↑/↓ move, Enter picks, Esc closes. The
 * value is the address; a repository from Settings shows its name.
 */
export function RepoBox({ facts, value, onChange, disabled, label = 'Repository', mark }: {
  facts: RepoFacts
  value: string
  onChange: (url: string) => void
  disabled?: boolean
  label?: string
  /** The "guessed" marking, if this field holds a guess. A sibling of the control,
   *  never inside a label: a button in a label activates the labelled control. */
  mark?: { marked: boolean; onClear: () => void }
}) {
  const shown = repoLabel(facts, value)
  const [draft, setDraft] = useState('')
  const [editing, setEditing] = useState(false)
  const text = editing ? draft : shown
  const [open, setOpen] = useState(false)
  const [active, setActive] = useState(-1)
  const input = useRef<HTMLInputElement>(null)
  const wrap = useRef<HTMLSpanElement>(null)
  const place = useListPlace(open, wrap, 320)
  const listId = useId()

  // The value follows the typing, so only a box that isn't being typed in counts as showing the choice.
  const rows = repoRows(facts, text, editing ? '' : value)
  const picks = rows.filter(pickable)

  const close = () => { setEditing(false); setOpen(false); setActive(-1) }
  const pick = (url: string) => { onChange(url); close() }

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
      if (row) pick(urlOf(row))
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
      <span className="muted">{label}</span>
      <input
        ref={input}
        type="text"
        role="combobox"
        aria-label={label}
        aria-describedby={mark?.marked ? guessMarkId('repository') : undefined}
        aria-expanded={open}
        aria-controls={listId}
        aria-autocomplete="list"
        aria-activedescendant={activeRow ? optionId(picks.indexOf(activeRow)) : undefined}
        className="mono"
        style={{ ...BARE, width: Math.min(Math.max((text || NO_REPOSITORY).length, 8), 40) + 'ch' }}
        autoComplete="off"
        spellCheck={false}
        placeholder={NO_REPOSITORY}
        value={text}
        disabled={disabled}
        onChange={(e) => { setDraft(e.target.value); setEditing(true); setOpen(true); setActive(-1); onChange(resolveRepo(facts, e.target.value)) }}
        onFocus={() => { setOpen(true); input.current?.select() }}
        onClick={() => setOpen(true)}
        onBlur={close}
        onKeyDown={onKey}
      />
      <button
        type="button"
        className="repo-box-chevron"
        aria-label="Show repositories"
        tabIndex={-1}
        disabled={disabled}
        onMouseDown={(e) => { e.preventDefault(); input.current?.focus(); setOpen(true) }}
      >
        <Down />
      </button>
      {mark && <GuessMark field="repository" marked={mark.marked} onClear={mark.onClear} />}
      {open && place && (
        <div id={listId} role="listbox" aria-label={`${label.replace(/y$/, 'ie')}s`} className="model-box-list" style={place}>
          {rows.map((r, i) => {
            if (r.kind === 'heading') return <div key={`h${i}`} role="presentation" className="model-box-heading">{r.text}</div>
            if (r.kind === 'note') return <div key={`n${i}`} role="option" aria-disabled="true" aria-selected={false} className="model-box-heading">{r.text}</div>
            const n = picks.indexOf(r)
            const chosen = urlOf(r) === value.trim()
            return (
              <div
                key={`o${i}`}
                id={optionId(n)}
                role="option"
                tabIndex={-1}
                aria-selected={chosen}
                className={n === active ? 'model-box-option is-active' : 'model-box-option'}
                onMouseDown={(e) => { e.preventDefault(); pick(urlOf(r)) }}
                onMouseEnter={() => setActive(n)}
              >
                <span className={r.kind === 'none' ? undefined : 'mono'}>{r.text}</span>
                {r.kind === 'registered' && <>{' '}<span className="muted mono">{r.where}</span></>}
              </div>
            )
          })}
        </div>
      )}
    </span>
  )
}
