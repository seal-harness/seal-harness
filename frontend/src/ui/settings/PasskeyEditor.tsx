import { useEffect, useState } from 'react'
import type { Passkey } from '../../core/api/access'
import type { AuthStatus } from '../../core/api/auth'
import { addedViaText, isLastUsable, labelProblem, type AccessPage } from '../../core/settings/access'
import { usePorts, useStore } from '../bind/core'
import { CopyCommand } from '../setup/parts'
import { useAccess } from '../shell/access'
import { ActionFailed } from '../automation/ActionFailed'
import { ConfirmDialog } from './ConfirmDialog'
import { clockTime, SaveFailed, SaveStatus } from './results'
import { StatePill } from './StatePill'
import { BackToList } from './steps'

const NARROW = { maxWidth: 640 }

export function shortDate(iso: string | null): string {
  const t = iso === null ? NaN : Date.parse(iso)
  return Number.isFinite(t) ? new Date(t).toLocaleDateString([], { day: 'numeric', month: 'short', year: 'numeric' }) : 'Not recorded'
}

/** Whether access control is on, as a pill for the page head. */
export function AccessPill({ status }: { status: AuthStatus | null }) {
  if (status === null) return null
  return status.state === 'passkey' ? <StatePill text="Access control is on" tone="ok" /> : <StatePill text="Access control is off" tone="warn" />
}

/** Turning access control off (or on) is done in a terminal, never from the web page. */
export function SwitchOffHelp({ status }: { status: AuthStatus | null }) {
  if (status !== null && status.state !== 'passkey') {
    return (
      <div className="col-4" style={NARROW}>
        <span className="t-label">Access control is off</span>
        <span className="t-meta">Anyone who can reach this address has full control. To turn it on, run this in a terminal on the machine that runs Seal Harness and open the link it prints.</span>
        <CopyCommand command="seal access-control enroll" />
      </div>
    )
  }
  return (
    <div className="col-4" style={NARROW}>
      <span className="t-label">Switching access control off</span>
      <span className="t-meta">This can't be done from the web page. Stop Seal Harness, then run this in a terminal on the machine that runs it. Passkeys are kept, and anyone who can reach the address gets full control until it is on again.</span>
      <CopyCommand command="seal access-control disable --yes" />
    </div>
  )
}

/** One passkey: its name can change, it can be removed; signing out (when signed in with a passkey) ends this browser's sign-in. */
export function PasskeyEditor({ passkey: p, all, page, onTyped }: { passkey: Passkey; all: readonly Passkey[]; page: AccessPage; onTyped: (typed: boolean) => void }) {
  const ports = usePorts()
  const status = useStore(page.status)
  const [label, setLabel] = useState(p.label)
  const [at, setAt] = useState(0)
  const renaming = useStore(page.rename)
  const leaving = useStore(page.signOut)
  const removing = useStore(page.remove)
  // Only a browser signed in with a passkey has a sign-in to end.
  const signedIn = useAccess().signOut !== null
  const [asking, setAsking] = useState(false)
  const last = isLastUsable(all, p)
  useEffect(() => { page.rename.reset(); page.remove.reset() }, [page])
  const changed = label.trim() !== p.label
  const problem = changed ? labelProblem(label) : null
  const edit = (v: string) => { setLabel(v); onTyped(v.trim() !== p.label) }
  const save = async () => {
    const s = await page.rename.start({ id: p.id, label })
    setAt(ports.clock.now())
    if (s.phase === 'done') { setLabel(label.trim()); onTyped(false) }
  }
  const remove = async () => {
    const s = await page.remove.start(p.id)
    setAt(ports.clock.now())
    setAsking(false)
    if (s.phase === 'done') onTyped(false)
  }
  const out = async () => {
    const s = await page.signOut.start(undefined)
    setAt(ports.clock.now())
    if (s.phase === 'done') window.location.reload()
  }
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">{p.label}</h2>
        <AccessPill status={status} />
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="field">
            <label htmlFor="pkName">Name</label>
            <input id="pkName" className="input" type="text" autoComplete="off" value={label} onChange={(e) => edit(e.target.value)} aria-describedby="pkNameHint" />
            <span className="hint" id="pkNameHint">Only a label for you. Renaming does not change how you sign in.</span>
          </div>
          <span className="hint"><span className="mono">seal access-control status</span> lists passkeys by the first eight characters of the id.</span>
          <div className="kv">
            <span>Id</span><span className="mono" style={{ wordBreak: 'break-all' }}>{p.id}</span>
            <span>Added</span><span>{shortDate(p.createdAt)} · {addedViaText(p.addedVia)}</span>
            <span>Registered for</span><span className="mono">{p.rpId}</span>
            <span>Works here</span><span>{p.current ? 'Yes' : 'No, it was registered for another address'}</span>
            <span>Sign-ins</span><span>{p.signCount}</span>
          </div>
        </div>
        {signedIn ? <div className="card" style={NARROW}>
          <div className="card-row">
            <div className="col-4 grow">
              <span className="t-label">Sign out of this browser</span>
              <span className="t-meta">Sessions keep running. You sign in again with a passkey that works{status?.rp_id ? ` on ${status.rp_id}` : ' here'}.</span>
              {leaving.phase === 'refused' || leaving.phase === 'failed' || leaving.phase === 'unknown'
                ? <span className="bad" role="alert">Not signed out ({clockTime(at)}): {leaving.error.message} This browser is still signed in.</span> : null}
            </div>
            <button type="button" className="btn btn-sm" disabled={leaving.phase === 'pending'} onClick={() => void out()}>Sign out</button>
          </div>
        </div> : null}
        <p className="t-meta" style={NARROW}>Lost every passkey? Access can be recovered from a terminal on the machine that runs Seal Harness: <span className="mono">seal access-control enroll</span> prints a one-time link for adding a new passkey. Nobody can do this from the web page.</p>
        <SwitchOffHelp status={status} />
      </div>
      <SaveFailed state={renaming} at={at} title="The name was not saved" />
      <ActionFailed state={removing} at={at} title="The passkey was not removed" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {renaming.phase === 'pending' || renaming.phase === 'unknown' || (renaming.phase === 'done' && !changed)
            ? <SaveStatus state={renaming} at={at} what="the name" />
            : removing.phase === 'unknown' ? <span className="warn">No answer from Seal, so it is not known whether the passkey was removed.</span>
            : last ? <span className="hint" id="pkLastWhy">This is the last passkey that signs in here. Add another before removing it.</span>
            : <span className="hint">{problem ?? (changed ? 'Nothing is stored until you press Save name.' : '')}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={!changed || problem !== null || renaming.phase === 'pending'} onClick={() => void save()}>Save name</button>
        {changed ? <button type="button" className="btn" onClick={() => edit(p.label)}>Revert</button> : null}
        <button type="button" className="btn btn-danger push" disabled={last} aria-describedby={last ? 'pkLastWhy' : undefined} onClick={() => setAsking(true)}>Remove passkey</button>
      </div>
      {asking ? (
        <ConfirmDialog title={<>Remove {p.label}?</>} confirm="Remove passkey" busy={removing.phase === 'pending'} onConfirm={() => void remove()} onCancel={() => setAsking(false)}>
          <p className="muted">A device that holds only this passkey can no longer sign in here. This cannot be undone.</p>
          {p.current ? null : <p className="muted">It was registered for another address and can't sign you in here anyway.</p>}
          {changed ? <p className="muted">The name you typed is dropped too.</p> : null}
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
