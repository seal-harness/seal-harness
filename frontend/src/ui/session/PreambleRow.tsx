import { memo } from 'react'
import type { PreambleRow as Row } from '../../core/transcript/messages'
import { Disclosure } from './Disclosure'
import { RowTools } from './RowTools'

const BODY = { whiteSpace: 'pre-wrap', overflowWrap: 'anywhere', margin: 0, maxHeight: 480, overflow: 'auto' } as const

/** What the model was sent before the first message (the system prompt, or its tools), closed with a one-line summary. */
export const PreambleRow = memo(function PreambleRow({ row, tabIndex = -1, targeted = false, open: given, onToggle, detail = 3 }: {
  row: Row
  tabIndex?: number
  targeted?: boolean
  /** Resolved above, so the detail level reaches it. */
  open?: boolean
  onToggle?: (next: boolean) => void
  /** The position in force, when nothing above resolves the open state. */
  detail?: number
}) {
  return (
    // Not a message, so not an article: a group the reading keys still step through.
    <div role="group" className={targeted ? 'msg is-target' : 'msg'} data-scroll-key={row.key} tabIndex={tabIndex} aria-label={row.title}>
      <div className="msg-meta">
        <span className="strong">Seal</span>
        <span>Sent to the model</span>
        <span className="push" />
        <RowTools anchor={row.key} entry={row.entry} title={row.title} what="part" forkAt={row.forkAt} />
      </div>
      <Disclosure label={row.title} summary={row.summary} open={given ?? (targeted || detail >= 3)} onToggle={onToggle}>
        <pre className={row.mono ? 'card card-pad mono' : 'card card-pad'} style={BODY}>{row.body}</pre>
      </Disclosure>
    </div>
  )
})
