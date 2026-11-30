import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { sendMessage } from '../../core/api/sessions'
import { isCommand, type Drafts } from '../../core/drafts/drafts'
import type { SendBlock } from '../../core/sessions/sending'
import { usePorts, useStore } from '../bind/core'

const BLOCKED: Record<SendBlock, string> = {
  offline: 'Sending is off until live updates are back',
  turn: 'A turn is running. Wait for it to end, or stop it.',
  question: 'Answer the question above first. This box does not answer it.',
}

/** The message box. It owns only its draft, so typing redraws nothing else. */
export function Composer({ sessionId, drafts, label, readOnly = false, blocked = null }: {
  sessionId: string; drafts: Drafts; label: string
  /** An archived session takes no messages; its draft is kept. */
  readOnly?: boolean
  /** Why nothing can be sent now; the text stays in the box. */
  blocked?: SendBlock | null
}) {
  const ports = usePorts()
  const draft = useStore(drafts.draft(sessionId))
  const [send] = useState(() => createAction((text: string) => sendMessage(ports, sessionId, text)))
  const state = useStore(send)
  const pending = state.phase === 'pending'
  const blank = draft.text.trim() === ''

  const submit = async () => {
    if (blank || pending || readOnly || blocked) return
    const text = draft.text
    drafts.sending(sessionId)
    const done = await send.start(text)
    if (done.phase === 'done') drafts.sent(sessionId, text)
    else if (done.phase === 'refused' || done.phase === 'failed') drafts.notSent(sessionId)
  }
  const dismiss = () => { send.reset(); drafts.dismiss(sessionId) }
  const unsure = (text: string) => (
    <>
      <span className="t-meta warn push" role="status">{text} Check the transcript before sending it again.</span>
      <button type="button" className="btn btn-sm" onClick={dismiss}>Dismiss</button>
    </>
  )

  const note =
    readOnly ? <span className="muted push nowrap">Archived sessions are read-only. Restore it to send.</span>
    : state.phase === 'unknown' ? unsure("Couldn't confirm the message arrived.")
    : draft.unsure && !pending ? unsure('The last Send may not have arrived.')
    : blocked ? <span className="t-meta warn push" role="status">{BLOCKED[blocked]}</span>
    : state.phase === 'refused' || state.phase === 'failed' ? <span className="t-meta bad push" role="status">{state.error.message} Your message is still here.</span>
    : !draft.saved ? <span className="t-meta warn push" role="status">This draft can't be kept if the page reloads.</span>
    : isCommand(draft.text) ? <span className="t-meta push">Runs as a command</span>
    : <span className="t-meta push">Ctrl Enter sends</span>

  return (
    <div className={readOnly ? 'composer is-off' : 'composer'}>
      <textarea
        rows={1}
        aria-label={`Message to ${label}`}
        placeholder={readOnly ? 'Restore this session to write a message' : `Message ${label}…`}
        disabled={readOnly}
        value={draft.text}
        onChange={(e) => { drafts.set(sessionId, e.target.value); if (state.phase === 'refused' || state.phase === 'failed') send.reset() }}
        onKeyDown={(e) => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) { e.preventDefault(); void submit() } }}
      />
      <div className="composer-bar">
        {note}
        <button type="button" className="btn btn-sm btn-primary" disabled={blank || pending || readOnly || blocked !== null} onClick={() => void submit()}>
          {pending && <span className="spin" aria-hidden="true" />}
          {pending ? 'Sending' : 'Send'}
        </button>
      </div>
    </div>
  )
}
