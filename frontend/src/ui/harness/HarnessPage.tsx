import { useEffect, useRef, useState } from 'react'
import { createAction, type ActionState } from '../../core/actions/runner'
import { acknowledgeTab, closeTab, destroyHarness, dismissTab, releaseHarness } from '../../core/api/tabs'
import { chatAddress, followTab, identityOf, isAdopted, isDead, isRawShell, statusText, tabTitle, type TabIdentity } from '../../core/harness/tabs'
import { format } from '../../core/routes'
import { findSession, sessionTitle, type Lists, type OpenTab } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'
import { WarnTriangle } from '../kit/icons'
import { CopyCommand } from '../setup/parts'
import { navigate, redirect } from '../shell/router'
import { ChatAddress } from './ChatAddress'
import { HarnessMark } from './HarnessGroup'

type Act = 'close' | 'dismiss' | 'acknowledge' | 'release' | 'destroy' | 'destroy-adopted'

/** Why an action didn't happen, or that it couldn't be confirmed. */
function problem(s: ActionState): string | null {
  if (s.phase === 'unknown') return "Couldn't confirm the change. The session list shows where it stands."
  if (s.phase === 'refused' || s.phase === 'failed') return s.error.message
  return null
}

const Spin = () => <span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />

/**
 * One open harness: its status, the session it works in, the command that
 * attaches a terminal, and Release / Destroy / Dismiss / Close. A harness has
 * no conversation of its own; its session has.
 */
export function HarnessPage({ index, lists }: { index: number; lists: Lists | undefined }) {
  const ports = usePorts()
  const seen = useRef<TabIdentity | null>(null)
  const [confirming, setConfirming] = useState(false)
  const [action] = useState(() => createAction(async ({ act, at }: { act: Act; at: number }) => {
    switch (act) {
      case 'close': return closeTab(ports, at)
      case 'dismiss': return dismissTab(ports, at)
      case 'acknowledge': return acknowledgeTab(ports, at)
      case 'release': return releaseHarness(ports, at)
      case 'destroy': return destroyHarness(ports, at, false)
      case 'destroy-adopted': return destroyHarness(ports, at, true)
    }
  }))
  const state = useStore(action)
  const [last, setLast] = useState<Act | null>(null)
  const tab = lists ? followTab(lists.tabs ?? [], index, seen.current) : null
  if (tab && !seen.current) seen.current = identityOf(tab)
  // Seal renumbers the tabs when one closes; the address follows this harness.
  useEffect(() => { if (tab && tab.index !== index) redirect({ page: 'harness', index: tab.index }) }, [tab, index])
  const shown = useRef(true)
  useEffect(() => { shown.current = true; return () => { shown.current = false } }, [])

  const run = async (act: Act, t: OpenTab) => {
    setLast(act)
    const r = await action.start({ act, at: t.index })
    // Gone from the list: back to the page every session starts from.
    if (r.phase === 'done' && act !== 'acknowledge' && shown.current) navigate({ page: 'start' })
  }

  if (!lists) {
    return <main className="main" aria-label="Harness"><div className="page-head"><h1 className="t-head"> </h1></div></main>
  }
  if (!tab) {
    return (
      <main className="main" aria-label="Harness">
        <div className="page-head"><h1 className="t-head">Harness</h1></div>
        <div className="editor-body">
          <div className="notice" role="status">
            <span className="grow">This harness is no longer open. It may have been closed or destroyed.</span>
            <a className="btn btn-sm" href={format({ page: 'start' })} onClick={(e) => { e.preventDefault(); navigate({ page: 'start' }) }}>New session</a>
          </div>
        </div>
      </main>
    )
  }

  const session = tab.sessionId ? findSession(lists, tab.sessionId) : undefined
  const adopted = isAdopted(tab)
  const dead = isDead(tab)
  const busy = state.phase === 'pending'
  const why = problem(state)
  const pending = (a: Act) => busy && last === a
  return (
    <main className="main" aria-label="Harness">
      <div className="page-head">
        <h1 className="t-head clip">{tabTitle(tab, lists)}</h1>
        {isRawShell(tab) && <span className="pill">raw</span>}
        {tab.origin && <span className="pill">{tab.origin}</span>}
        {tab.edited && <span className="pill pill-warn"><WarnTriangle />edited</span>}
      </div>
      <div className="editor-body">
        <div className="col-16" style={{ maxWidth: 640 }}>
          <div className="kv">
            <span>Status</span>
            <span className="row" style={{ gap: 4 }}>
              <HarnessMark tab={tab} />
              {statusText(tab)}
              {tab.stale && <span className="faint">(stale: Seal's last look failed, so this is the status from before)</span>}
            </span>
            <span>Associated session</span>
            {tab.sessionId ? (
              <a
                href={format({ page: 'session', id: tab.sessionId })}
                className="col-4"
                onClick={(e) => { e.preventDefault(); navigate({ page: 'session', id: tab.sessionId! }) }}
              >
                {session && <span>{sessionTitle(session)}</span>}
                <span className="t-meta mono">{tab.sessionId}</span>
              </a>
            ) : <span className="faint">No session associated yet.</span>}
            {session && <><span>Agent</span><span>{session.agent ?? '—'}</span></>}
            {session && <><span>Model</span><span>{session.model || '—'}</span></>}
            {session && <><span>Machine</span><span>{!session.machine || session.machine === 'local' ? 'This machine' : session.machine}</span></>}
            {chatAddress(tab) && <><span>Chat channels</span><ChatAddress tab={tab} /></>}
          </div>

          {tab.attachCommand && (
            <div className="col-4">
              <div className="t-label">Attach command</div>
              <CopyCommand command={tab.attachCommand} />
            </div>
          )}

          {tab.edited && (
            <div className="notice" role="status">
              <span className="warn" style={{ display: 'flex', marginTop: 4 }}><WarnTriangle /></span>
              <span className="grow">This harness's window was renamed or moved outside Seal.</span>
              <button type="button" className="btn btn-sm" disabled={busy} onClick={() => void run('acknowledge', tab)}>
                {pending('acknowledge') && <Spin />}Acknowledge
              </button>
            </div>
          )}

          <div className="col" style={{ borderTop: '1px solid var(--line)', paddingTop: 16 }}>
            {adopted && (
              <>
                <button type="button" className="btn btn-sm" style={{ alignSelf: 'flex-start' }} disabled={busy} onClick={() => void run('release', tab)}>
                  {pending('release') && <Spin />}Release (stop managing)
                </button>
                <span className="hint">
                  Seal stops managing this harness and unmarks its tmux window, retitling it “… (released)”, but leaves
                  the window and its processes running for you to keep using or clean up by hand. The session transcript is kept.
                </span>
              </>
            )}
            {!confirming ? (
              <button
                type="button"
                className="btn btn-sm btn-danger"
                style={{ alignSelf: 'flex-start' }}
                disabled={busy}
                onClick={() => (adopted ? setConfirming(true) : void run('destroy', tab))}
              >
                {pending('destroy') && <Spin />}Destroy harness
              </button>
            ) : (
              <div className="notice" role="alertdialog" aria-label="Destroy adopted harness">
                <div className="grow col">
                  <span>
                    This harness was adopted: Seal did not create it. Destroying it will <strong>kill the underlying tmux window
                    and its processes</strong>, not just stop managing it. This cannot be undone.
                  </span>
                  <div className="row">
                    <button type="button" className="btn btn-sm btn-danger" disabled={busy} onClick={() => { setConfirming(false); void run('destroy-adopted', tab) }}>
                      Confirm destroy
                    </button>
                    <button type="button" className="btn btn-sm" onClick={() => setConfirming(false)}>Cancel</button>
                  </div>
                </div>
              </div>
            )}
            <span className="hint">Ends the harness's processes and archives its session (the transcript is kept on disk).</span>
            {dead ? (
              <>
                <button type="button" className="btn btn-sm" style={{ alignSelf: 'flex-start' }} disabled={busy} onClick={() => void run('dismiss', tab)}>
                  {pending('dismiss') && <Spin />}Dismiss
                </button>
                <span className="hint">Takes this {statusText(tab).toLowerCase()} harness off the list. Its session stays.</span>
              </>
            ) : (
              <>
                <button type="button" className="btn btn-sm" style={{ alignSelf: 'flex-start' }} disabled={busy} onClick={() => void run('close', tab)}>
                  {pending('close') && <Spin />}Close tab
                </button>
                <span className="hint">Takes this harness off the session list.</span>
              </>
            )}
            {why && <span className="t-meta bad" role="status">{why}</span>}
          </div>
        </div>
      </div>
    </main>
  )
}
