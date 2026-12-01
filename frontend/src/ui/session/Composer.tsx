import { useState, type Ref } from 'react'
import { createAction } from '../../core/actions/runner'
import { sendMessage } from '../../core/api/sessions'
import { attachmentLimits } from '../../core/attachments/limits'
import { sendRefusalText, TRAY_BLOCK_TEXT, type Tray } from '../../core/attachments/tray'
import { isCommand, type Drafts } from '../../core/drafts/drafts'
import type { SendBlock } from '../../core/sessions/sending'
import { usePorts, useStore } from '../bind/core'
import { AttachButton, AttachedFiles, DropHint, useDropAndPaste } from './Attachments'

const BLOCKED: Record<SendBlock, string> = {
  offline: 'Sending is off until live updates are back',
  turn: 'A turn is running. Wait for it to end, or stop it.',
  question: 'Answer the question above first. This box does not answer it.',
}

/** The message box. It owns only its draft, so typing redraws nothing else. */
export function Composer({ sessionId, drafts, tray, box, label, provider = null, readOnly = false, blocked = null }: {
  sessionId: string; drafts: Drafts; label: string
  /** The files going with the message (see useTray). */
  tray: Tray
  box?: Ref<HTMLTextAreaElement>
  /** The provider that receives attached images. */
  provider?: string | null
  /** An archived session takes no messages; its draft is kept. */
  readOnly?: boolean
  /** Why nothing can be sent now; the text stays in the box. */
  blocked?: SendBlock | null
}) {
  const ports = usePorts()
  const draft = useStore(drafts.draft(sessionId))
  const [send] = useState(() => createAction((m: { text: string; ids: string[] }) => sendMessage(ports, sessionId, m.text, m.ids)))
  const state = useStore(send)
  const files = useStore(tray)
  const drop = useDropAndPaste(tray, !readOnly)
  const pending = state.phase === 'pending'
  const filesBlock = tray.block(draft.text, isCommand)
  const blank = draft.text.trim() === '' && files.chips.length === 0
  const cannot = blank || pending || readOnly || blocked !== null || filesBlock !== null

  const submit = async () => {
    if (cannot) return
    const text = draft.text
    const ids = tray.ids()
    drafts.sending(sessionId)
    const done = await send.start({ text, ids })
    if (done.phase === 'done') { drafts.sent(sessionId, text); tray.sent(ids) }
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
    : state.phase === 'refused' || state.phase === 'failed' ? <span className="t-meta bad push" role="status">{sendRefusalText(state.error, attachmentLimits(ports).limits() ?? undefined)} Your message is still here.</span>
    : filesBlock ? <span className="t-meta warn push" role="status">{TRAY_BLOCK_TEXT[filesBlock]}</span>
    : !draft.saved ? <span className="t-meta warn push" role="status">This draft can't be kept if the page reloads.</span>
    : isCommand(draft.text) && files.chips.length === 0 ? <span className="t-meta push">Runs as a command</span>
    : <span className="t-meta push">Ctrl Enter sends</span>

  return (
    <div className={readOnly ? 'composer is-off' : 'composer'} {...drop.zone}>
      <DropHint over={drop.over} />
      <textarea
        ref={box}
        rows={1}
        aria-label={`Message to ${label}`}
        placeholder={readOnly ? 'Restore this session to write a message' : `Message ${label}…`}
        disabled={readOnly}
        value={draft.text}
        onChange={(e) => { drafts.set(sessionId, e.target.value); if (state.phase === 'refused' || state.phase === 'failed') send.reset() }}
        onKeyDown={(e) => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) { e.preventDefault(); void submit() } }}
        onPaste={drop.onPaste}
      />
      {!readOnly && <AttachedFiles tray={tray} provider={provider} />}
      <div className="composer-bar">
        {note}
        {!readOnly && <AttachButton tray={tray} />}
        <button type="button" className="btn btn-sm btn-primary" disabled={cannot} onClick={() => void submit()}>
          {pending && <span className="spin" aria-hidden="true" />}
          {pending ? 'Sending' : 'Send'}
        </button>
      </div>
    </div>
  )
}
