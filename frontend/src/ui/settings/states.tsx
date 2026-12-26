import type { ReactNode } from 'react'
import type { ApiError } from '../../core/api/client'
import { Cross } from './icons'
import { BackHead, BackToList } from './steps'

const SPIN = { width: 12, height: 12 }
const PAD = { padding: '12px 16px' }
const TOP = { justifyContent: 'flex-start' }
const CARD = { maxWidth: 640 }

export type ListPhase = { phase: 'loading' | 'ready' | 'failed'; hasData: boolean }

/**
 * The list column. A list that hasn't loaded shows neither a count nor a
 * create button, so a failed load never looks like an empty list.
 */
export function ListColumn({ title, noun, state, count, action, failed, children }: {
  title: string
  noun: string
  state: ListPhase
  count: number
  action?: ReactNode
  /** Said in place of "List not loaded" when the page knows why. */
  failed?: ReactNode
  children: ReactNode
}) {
  const loaded = state.hasData
  return (
    <section className="list" aria-label={title} data-loaded={loaded}>
      <div className="list-head">
        <h2 className="t-head">{title}</h2>
        {loaded ? <span className="t-meta">{count}</span> : null}
        {loaded ? action : null}
      </div>
      {loaded ? children
        : state.phase === 'failed' && failed ? failed
        : state.phase === 'failed' ? <div className="row t-meta" style={PAD}><span className="bad" style={{ display: 'flex' }}><Cross /></span>List not loaded</div>
        : <div className="t-meta" style={PAD}>{noun} appear here when they load</div>}
    </section>
  )
}

export function EditorLoading({ text }: { text: string }) {
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <span className="result is-working" role="status"><span className="spin" aria-hidden="true" style={SPIN} />{text}</span>
      </div>
      <div className="editor-body" />
    </div>
  )
}

/** The failure card in place of the editor when a list could not be loaded. */
export function EditorLoadFailed({ what, error, onRetry }: { what: string; error: ApiError; onRetry: () => void }) {
  return (
    <div className="editor">
      <BackHead />
      <div className="editor-body">
        <div className="fail" style={CARD} role="alert">
          <div className="fail-head">
            <span className="mark mark-bad" role="img" aria-label="Failed"><Cross size={10} /></span>
            <span className="t-head">Could not load your {what}</span>
          </div>
          <div className="fail-body">
            <p>{error.message} Loading changes nothing, so your {what} are as you left them.</p>
            <p className="t-label" style={{ marginTop: 8 }}>What to try</p>
            <ol>
              <li>Try again. A short interruption on the server is the usual cause.</li>
              <li>If it keeps failing, tell whoever runs this server what this card says.</li>
            </ol>
          </div>
          <div className="fail-actions">
            <button type="button" className="btn btn-sm btn-primary" onClick={onRetry}>Try again</button>
          </div>
        </div>
      </div>
    </div>
  )
}

export function EditorEmpty({ text }: { text: string }) {
  return (
    <div className="editor">
      <BackHead />
      <div className="empty" style={{ ...TOP, padding: 24 }}><span className="muted">{text}</span></div>
    </div>
  )
}

/** The list's empty state: what the thing is for, and at most one button. */
export function ListEmpty({ title, text, children }: { title: string; text: string; children?: ReactNode }) {
  return (
    <div className="empty" style={{ ...TOP, padding: '24px 16px' }}>
      <span className="t-label">{title}</span>
      <p className="muted">{text}</p>
      {children}
    </div>
  )
}
