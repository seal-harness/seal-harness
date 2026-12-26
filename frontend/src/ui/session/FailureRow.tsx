import { memo, useState } from 'react'
import type { ActionState } from '../../core/actions/runner'
import type { FailedMessage } from '../../core/drafts/sendAgain'
import { messageTime, type MessageRow as Row } from '../../core/transcript/messages'
import { Cross } from '../kit/icons'
import { RowTools } from './RowTools'

/** Puts a failed message back in this session's message box; never sends it. */
export type SendAgain = {
  /** The box already holds text or files. */
  hasDraft(): boolean
  /** Resolves with the names of files Seal no longer has. */
  put(message: FailedMessage): Promise<string[]>
}

/** Sends "continue" to the session, the way the message box sends a message. */
export type Continue = {
  send(): Promise<ActionState>
}

const CARD = { gap: 0 }

const list = (names: string[]) =>
  names.length === 1 ? names[0]! : `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]!}`

/**
 * A turn that failed, as a card: what failed, that work already done
 * stays, Continue where a message can be sent, and Send again when the
 * turn's message is known. Send again only fills the box, and asks before
 * replacing a draft.
 */
export const FailureRow = memo(function FailureRow({ row, message, sendAgain, cont = null, tabIndex = -1, targeted = false }: {
  row: Row
  /** The failed turn's message; null when it isn't known. */
  message: FailedMessage | null
  /** Null when nothing can be put back, e.g. in an archived session. */
  sendAgain: SendAgain | null
  /** Null where nothing can be sent now, e.g. archived, offline or waiting on a question. */
  cont?: Continue | null
  tabIndex?: number
  targeted?: boolean
}) {
  const [step, setStep] = useState<'idle' | 'asking' | { missing: string[] }>('idle')
  const [continued, setContinued] = useState<ActionState>({ phase: 'idle' })
  const goOn = async () => {
    if (!cont) return
    setContinued({ phase: 'pending' })
    setContinued(await cont.send())
  }
  const again = message && sendAgain ? message : null
  const time = messageTime(row.at)
  const put = async (m: FailedMessage) => {
    if (!sendAgain) return
    const missing = await sendAgain.put(m)
    setStep({ missing })
  }
  const start = (m: FailedMessage) => {
    if (sendAgain?.hasDraft()) setStep('asking')
    else void put(m)
  }
  return (
    <article className={targeted ? 'fail msg is-target' : 'fail msg'} style={CARD} data-scroll-key={row.key} tabIndex={tabIndex} aria-label="Turn failed">
      <div className="fail-head">
        <span className="mark mark-bad" aria-hidden="true"><Cross /></span>
        <span className="t-head">{row.text.replace(/^⚠\s*/, '')}</span>
        {time ? <span className="t-meta muted push nowrap">failed <time dateTime={row.at}>{time}</time></span> : <span className="push" />}
        {row.entry !== null ? <RowTools anchor={row.key} entry={row.entry} title="Turn failed" forkAt={row.forkAt} /> : null}
      </div>
      <div className="fail-body">
        <div>The agent stopped partway. Commands it had already run and files it had already changed stay as they are.</div>
      </div>
      {again || cont ? (
        <div className="fail-actions">
          {again && step === 'asking' ? (
            <>
              <span>The message box already has a draft. Replace it with this message?</span>
              <button type="button" className="btn btn-sm btn-primary" onClick={() => void put(again)}>Replace draft</button>
              <button type="button" className="btn btn-sm" onClick={() => setStep('idle')}>Keep draft</button>
            </>
          ) : (
            <>
              {cont ? <button type="button" className="btn btn-sm btn-primary" disabled={continued.phase === 'pending'} onClick={() => void goOn()}>Continue</button> : null}
              {again ? <button type="button" className={cont ? 'btn btn-sm' : 'btn btn-sm btn-primary'} onClick={() => start(again)}>Send again</button> : null}
              {continued.phase === 'done' ? (
                <span className="t-meta" role="status">Sent "continue".</span>
              ) : continued.phase === 'refused' || continued.phase === 'failed' ? (
                <span className="t-meta bad" role="status">Not sent. {continued.error.message}</span>
              ) : continued.phase === 'unknown' ? (
                <span className="t-meta warn" role="status">Couldn't confirm "continue" arrived. Check the transcript before sending it again.</span>
              ) : step !== 'idle' && step !== 'asking' ? (
                <span className="t-meta" role="status">
                  Put back in the message box. Nothing was sent.
                  {step.missing.length > 0 ? ` Seal no longer has ${list(step.missing)}, so ${step.missing.length === 1 ? 'it was' : 'they were'} not put back.` : ''}
                </span>
              ) : (
                <span className="t-meta muted">
                  {cont && again ? 'Continue tells the agent to go on. Send again puts your message back in the box without sending it.'
                    : cont ? 'Continue tells the agent to go on.'
                    : 'Puts the message back in the box. Nothing is sent until you press Send.'}
                </span>
              )}
            </>
          )}
        </div>
      ) : null}
    </article>
  )
})
