import { useEffect, useId, useMemo, useRef, useState, type KeyboardEvent, type RefObject } from 'react'
import { chosenKey, jumpResults, moveChoice, type JumpItem } from '../../core/jump/search'
import type { Lists } from '../../core/wire/session'
import { SECTIONS } from '../settings/SubNav'
import { navigate } from './router'

// The dialog covers the window; the scrim and the box inside it carry the design's look.
const COVER = { position: 'fixed', inset: 0, width: '100%', height: '100%', maxWidth: 'none', maxHeight: 'none', margin: 0, padding: 0, border: 0, background: 'transparent' } as const
const SCRIM = { alignItems: 'flex-start', padding: '120px 0 0' } as const
const ROW = { flexDirection: 'row', alignItems: 'center', gap: 12 } as const
const GROUP = { padding: '12px 16px 4px' } as const

function Label({ item }: { item: JumpItem }) {
  if (!item.match) return <>{item.label}</>
  const [a, b] = item.match
  return <>{item.label.slice(0, a)}<span className="acc strong">{item.label.slice(a, b)}</span>{item.label.slice(b)}</>
}

/** Opens the browser's own modal dialog: focus stays inside, Esc closes. */
function useModal(dialog: RefObject<HTMLDialogElement | null>, first: RefObject<HTMLElement | null>) {
  useEffect(() => {
    const d = dialog.current
    if (!d || d.open) return
    if (typeof d.showModal === 'function') d.showModal()
    else d.setAttribute('open', '')
    first.current?.focus()
  }, [dialog, first])
}

function JumpDialog({ lists, onClose }: { lists: Lists | undefined; onClose: () => void }) {
  const ref = useRef<HTMLDialogElement>(null)
  const input = useRef<HTMLInputElement>(null)
  useModal(ref, input)
  const id = useId()
  const [query, setQuery] = useState('')
  const [picked, setPicked] = useState<string | undefined>()
  const items = useMemo(() => jumpResults(lists, query, SECTIONS), [lists, query])
  const chosen = chosenKey(items, picked)
  const optionId = (key: string) => `${id}-${key}`
  const open = (item: JumpItem) => { onClose(); navigate(item.target) }
  const onKey = (e: KeyboardEvent) => {
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      e.preventDefault()
      setPicked(moveChoice(items, chosen, e.key === 'ArrowDown' ? 1 : -1))
    } else if (e.key === 'Enter') {
      e.preventDefault()
      const item = items.find((i) => i.key === chosen)
      if (item) open(item)
    }
  }
  useEffect(() => { if (chosen) document.getElementById(optionId(chosen))?.scrollIntoView?.({ block: 'nearest' }) })
  const groups = (['Sessions', 'Settings'] as const).map((g) => ({ g, rows: items.filter((i) => i.group === g) })).filter((x) => x.rows.length > 0)
  const q = query.trim()
  return (
    <dialog ref={ref} aria-labelledby={`${id}-title`} style={COVER} onClose={onClose} onCancel={(e) => { e.preventDefault(); onClose() }}>
      <div className="scrim" style={SCRIM}>
        <div className="dialog" style={{ width: 600 }}>
          <div className="col" style={{ padding: '16px 16px 12px', borderBottom: '1px solid var(--line)' }}>
            <div className="row">
              <h2 className="t-label" id={`${id}-title`}>Jump to</h2>
              <span className="t-meta push" role="status">{q ? `${items.length} ${items.length === 1 ? 'result' : 'results'} for "${q}"` : ''}</span>
            </div>
            <input
              type="text"
              className="input"
              role="combobox"
              aria-label="Search sessions and settings"
              aria-expanded="true"
              aria-controls={`${id}-list`}
              aria-activedescendant={chosen ? optionId(chosen) : undefined}
              autoComplete="off"
              ref={input}
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              onKeyDown={onKey}
            />
          </div>
          <div id={`${id}-list`} role="listbox" aria-label="Results" style={{ overflowY: 'auto' }}>
            {groups.map(({ g, rows }) => (
              <div key={g} role="group" aria-labelledby={`${id}-${g}`}>
                <div className="subnav-group" style={GROUP} id={`${id}-${g}`}>{g}</div>
                {rows.map((item) => (
                  <button
                    key={item.key}
                    id={optionId(item.key)}
                    type="button"
                    role="option"
                    tabIndex={-1}
                    aria-selected={item.key === chosen}
                    className={item.key === chosen ? 'lrow is-active' : 'lrow'}
                    style={ROW}
                    onClick={() => open(item)}
                  >
                    <span className="grow col-4" style={{ gap: 0 }}>
                      <span className="clip"><Label item={item} /></span>
                      <span className="t-meta clip">{item.detail}</span>
                    </span>
                    {item.key === chosen ? <span className="kbd" aria-hidden="true">Enter</span> : null}
                  </button>
                ))}
              </div>
            ))}
            {items.length === 0 ? <p className="t-meta" style={{ padding: '12px 16px', margin: 0 }}>No session title or settings page matches.</p> : null}
          </div>
          <div className="t-meta" style={{ padding: '12px 16px' }}>This searches session titles, not message text.</div>
          <div className="row-16 t-meta" style={{ padding: '12px 16px', background: 'var(--sunken)' }} aria-hidden="true">
            <span className="row" style={{ gap: 4 }}><span className="kbd">↑</span><span className="kbd">↓</span>move</span>
            <span className="row" style={{ gap: 4 }}><span className="kbd">Enter</span>open</span>
            <span className="row" style={{ gap: 4 }}><span className="kbd">Esc</span>close</span>
          </div>
        </div>
      </div>
    </dialog>
  )
}

/** The top bar's "Jump to" button, also opened with Ctrl K or ⌘ K. */
export function JumpTo({ lists }: { lists: Lists | undefined }) {
  const [open, setOpen] = useState(false)
  // Where focus was before the dialog opened; it goes back there on close.
  const returnTo = useRef<Element | null>(null)
  const show = () => {
    returnTo.current = document.activeElement
    setOpen(true)
  }
  const close = () => setOpen(false)
  // Once the dialog is gone (the page behind is inert while it is open).
  useEffect(() => {
    if (open) return
    const back = returnTo.current
    returnTo.current = null
    if (back instanceof HTMLElement && back.isConnected) back.focus()
  }, [open])
  useEffect(() => {
    const onKey = (e: globalThis.KeyboardEvent) => {
      if ((e.ctrlKey || e.metaKey) && !e.altKey && !e.shiftKey && e.key.toLowerCase() === 'k') {
        e.preventDefault()
        // Not over another open dialog, and not twice.
        if (document.querySelector('dialog[open]')) return
        returnTo.current = document.activeElement
        setOpen(true)
      }
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [])
  return (
    <>
      <button type="button" className="btn btn-sm push" aria-keyshortcuts="Control+K Meta+K" onClick={show}>
        <span className="muted">Jump to</span><span className="kbd" aria-hidden="true">Ctrl K</span>
      </button>
      {open ? <JumpDialog lists={lists} onClose={close} /> : null}
    </>
  )
}
