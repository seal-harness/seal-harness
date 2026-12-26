import { useId, useMemo, useRef, useState, type KeyboardEvent, type MouseEvent } from 'react'
import { readJson } from '../../core/transcript/audit'
import { Check, Cross } from '../kit/icons'
import { useModal } from '../kit/useModal'
import { copyText } from '../platform/clipboard'
import { JsonTree } from './JsonTree'

type Tab = 'formatted' | 'raw'

/**
 * One transcript entry exactly as recorded, in the browser's own modal
 * dialog: as a tree with JSON held in strings opened up, or as indented
 * text. Copy copies the entry as stored. Escape, Close or a click beside
 * the dialog closes it.
 */
export function RawJsonDialog({ title, text, onClose }: { title: string; text: string; onClose: () => void }) {
  const ref = useRef<HTMLDialogElement>(null)
  const close = useRef<HTMLButtonElement>(null)
  useModal(ref, close)
  const id = useId()
  const { value, pretty } = useMemo(() => readJson(text), [text])
  const [tab, setTab] = useState<Tab>(value === undefined ? 'raw' : 'formatted')
  const [copied, setCopied] = useState<boolean | null>(null)
  const onKey = (e: KeyboardEvent) => {
    // The transcript behind has its own keys; none of them act while this is open.
    e.stopPropagation()
    if (e.key === 'Escape') {
      e.preventDefault()
      onClose()
    }
  }
  // A click on the dialog itself, not on anything in it, is a click on the backdrop.
  const onBackdrop = (e: MouseEvent) => {
    if (e.target === e.currentTarget) onClose()
  }
  const tabButton = (t: Tab, label: string) => (
    <button type="button" role="tab" id={`${id}-${t}`} aria-selected={tab === t} aria-controls={`${id}-panel`} className={`btn btn-sm${tab === t ? ' btn-primary' : ''}`} disabled={t === 'formatted' && value === undefined} onClick={() => setTab(t)}>
      {label}
    </button>
  )
  return (
    // oxlint-disable-next-line jsx-a11y/click-events-have-key-events, jsx-a11y/no-noninteractive-element-interactions -- Escape closes it from the keyboard.
    <dialog ref={ref} className="dialog rawjson" aria-labelledby={`${id}-title`} onKeyDown={onKey} onClick={onBackdrop} onClose={onClose} onCancel={(e) => { e.preventDefault(); onClose() }}>
      <div className="rawjson-bar">
        <h2 className="t-head clip" id={`${id}-title`}>{title}</h2>
        <span className="row" role="tablist" aria-label="Show as">
          {tabButton('formatted', 'Formatted')}
          {tabButton('raw', 'Raw')}
        </span>
        <span className="row push" style={{ flexShrink: 0 }}>
          {copied === true ? <span className="result" role="status"><Check />Copied</span> : null}
          {copied === false ? <span className="t-meta bad" role="status">The browser didn&apos;t allow copying.</span> : null}
          <button type="button" className="btn btn-sm" title="Copies the entry exactly as recorded" onClick={() => void copyText(text).then(setCopied)}>Copy</button>
          <button ref={close} type="button" className="btn btn-sm" onClick={onClose}><Cross />Close</button>
        </span>
      </div>
      <div className="rawjson-body" id={`${id}-panel`} role="tabpanel" aria-labelledby={`${id}-${tab}`} tabIndex={0}>
        {tab === 'formatted' ? <JsonTree value={value} /> : <pre className="mono">{pretty}</pre>}
      </div>
    </dialog>
  )
}
