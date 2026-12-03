import { useEffect, useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Repo } from '../../core/api/repos'
import {
  checkBlocked, formOfRepo, HOSTS, repoChanged, vaultKeyFor, repoChangeProblem, repoDrift, repoOnReload, SIGN_IN, keepsSignInKind, signInChangeProblem, splitAddress,
  type RepoForm, type ReposPage, type SignInChange,
} from '../../core/settings/repos'
import { usePorts, useStore } from '../bind/core'
import { ChangedElsewhere, ChooseVersion } from './ChangedElsewhere'
import { ConfirmDialog } from './ConfirmDialog'
import { PublicKeyCard } from './PublicKeyCard'
import { RepoCheckResult } from './RepoCheckResult'
import { SaveFailed, SaveStatus } from './results'
import { SignInOptions } from './SignInOptions'
import { BackToList } from './steps'

const TOKEN_KINDS = ['pat', 'machine_user'] as const

/**
 * Asks before switching a token repository to the other token sign-in, or a
 * bot account to another bot account (keeping its token unless a new one is typed), then
 * makes the change in one step. Seal stores the new token before it
 * switches, so a failure on the way keeps the current sign-in.
 */
function ChangeSignIn({ repo: r, page, onClose }: { repo: Repo; page: ReposPage; onClose: () => void }) {
  const ports = usePorts()
  const other = r.signIn === 'pat' ? 'machine_user' : 'pat'
  const [c, setC] = useState<SignInChange>({ kind: other, username: '', token: '' })
  const [at, setAt] = useState(0)
  const [change] = useState(() => createAction(async (sent: SignInChange) => {
    const res = await page.changeSignIn(r.id, sent)
    setAt(ports.clock.now())
    if (res.ok) onClose()
    return res
  }))
  const changing = useStore(change)
  const problem = signInChangeProblem(r, c)
  return (
    <ConfirmDialog
      title={<>Change how Seal signs in to {r.id}?</>}
      confirm="Change sign-in"
      busy={problem !== null || changing.phase === 'pending'}
      onConfirm={() => void change.start(c)}
      onCancel={onClose}
    >
      <p className="muted">Seal stores the new token first, then switches the repository to it, and only then removes the old token, unless it is a stored secret you chose, which stays. If a step fails, the repository keeps signing in as it does now.</p>
      <SignInOptions id="rpNewSign" value={c.kind} kinds={TOKEN_KINDS} onChange={(k) => { if (k !== 'deploy_key') setC({ ...c, kind: k }) }} />
      {c.kind === 'machine_user' ? (
        <div className="field"><label htmlFor="rpNewUser">Bot account</label><input id="rpNewUser" className="input" type="text" autoComplete="off" spellCheck={false} value={c.username} placeholder={c.kind === r.signIn ? r.username ?? '' : ''} onChange={(e) => setC({ ...c, username: e.target.value })} /></div>
      ) : null}
      <div className="field">
        <label htmlFor="rpNewToken">Access token for the new sign-in</label>
        <input id="rpNewToken" className="input" type="password" autoComplete="new-password" spellCheck={false} value={c.token} aria-describedby={keepsSignInKind(r, c) ? 'rpNewTokenHint' : undefined} onChange={(e) => setC({ ...c, token: e.target.value })} />
        {keepsSignInKind(r, c) ? <span className="hint" id="rpNewTokenHint">Leave it empty to keep the token Seal has for this repository.</span> : null}
      </div>
      <span className="hint">{problem ?? ''}</span>
      {changing.phase === 'unknown' ? <p className="warn">No answer from Seal, so it is not known whether the sign-in changed. The list was loaded again and shows what Seal has.</p> : null}
      <SaveFailed state={changing} at={at} title="The sign-in was not changed" revert={false} />
    </ConfirmDialog>
  )
}

/** One repository. Its address can change; its sign-in is shown as stored; a token is write-only. */
export function RepositoryEditor({ repo: r, page, onTyped }: { repo: Repo; page: ReposPage; onTyped: (typed: boolean) => void }) {
  const ports = usePorts()
  const [form, setForm] = useState<RepoForm>(() => formOfRepo(r))
  // The version the form started from, and the last version seen in the list.
  const [base, setBase] = useState(r)
  const [seen, setSeen] = useState(r)
  if (seen !== r) {
    const next = repoOnReload(base, form, r)
    setSeen(r)
    setBase(next.base)
    setForm(next.form)
  }
  const drift = repoDrift(base, form, r)
  const [at, setAt] = useState(0)
  const [asking, setAsking] = useState(false)
  const edit = (f: RepoForm) => { setForm(f); onTyped(repoChanged(r, f)) }
  const [save] = useState(() => createAction(async ({ f, from }: { f: RepoForm; from: Repo }) => {
    const res = await page.save(r.id, f, from)
    setAt(ports.clock.now())
    if (res.ok) { setForm(formOfRepo(res.value)); setBase(res.value); onTyped(false) }
    return res
  }))
  const [remove] = useState(() => createAction(async () => {
    const res = await page.remove(r.id)
    setAt(ports.clock.now())
    setAsking(false)
    if (res.ok) onTyped(false)
    return res
  }))
  const saving = useStore(save)
  const removing = useStore(remove)
  const offer = useStore(page.signInChange)
  const check = useStore(page.checks)[r.id]
  const [switching, setSwitching] = useState(false)
  useEffect(() => page.checkSignInChange(), [page])
  const address = splitAddress(r.url)
  const changed = repoChanged(r, form)
  const problem = repoChangeProblem(r, form)
  const token = r.signIn !== 'deploy_key'
  const blocked = checkBlocked(r, form)
  const test = () => void page.check(r.id)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">{r.id}</h2>
        <span className="pill">{SIGN_IN[r.signIn].label}</span>
        {changed ? <span className="unsaved">Unsaved</span> : null}
      </div>
      <div className="editor-body">
        <div className="editor-form">
          {address ? (
            <div className="row-16">
              <div className="field" style={{ width: 160 }}>
                <label htmlFor="rpHost">Host</label>
                <select id="rpHost" className="select" value={address.host} disabled>
                  {[...new Set([address.host, ...HOSTS])].map((h) => <option key={h}>{h}</option>)}
                </select>
              </div>
              <div className="field grow"><label htmlFor="rpOwner">Owner</label><input id="rpOwner" className="input" type="text" autoComplete="off" spellCheck={false} value={form.owner} onChange={(e) => edit({ ...form, owner: e.target.value })} /></div>
              <div className="field grow"><label htmlFor="rpName">Repository</label><input id="rpName" className="input" type="text" autoComplete="off" spellCheck={false} value={form.name} onChange={(e) => edit({ ...form, name: e.target.value })} /></div>
            </div>
          ) : (
            <div className="field"><label htmlFor="rpUrl">Address</label><input id="rpUrl" className="input mono" type="text" value={r.url} readOnly /></div>
          )}
          <SignInOptions
            id="rpSign"
            value={r.signIn}
            note={offer !== 'offered' ? undefined
              : token ? `To switch between an access token and a bot account${r.signIn === 'machine_user' ? ', or to another bot account' : ''}, use Change sign-in. The current sign-in keeps working until the new one is stored.`
              : "A deploy key can't be switched here. To switch, remove this repository and add it again with the new sign-in."}
          />
          {offer === 'offered' && token ? (
            <div className="row-12"><button type="button" className="btn" onClick={() => setSwitching(true)}>Change sign-in…</button></div>
          ) : null}
          {r.signIn === 'machine_user' ? (
            <div className="field"><label htmlFor="rpUser">Bot account</label><input id="rpUser" className="input" type="text" value={r.username ?? ''} readOnly /></div>
          ) : null}
          {token ? (
            <div className="field">
              <label htmlFor="rpToken">New access token</label>
              <input id="rpToken" className="input" type="password" autoComplete="new-password" spellCheck={false} value={form.token} onChange={(e) => edit({ ...form, token: e.target.value })} aria-describedby="rpTokenHint" />
              <span className="hint" id="rpTokenHint">The stored token is never shown. Typing a new one replaces it in the vault as <span className="mono">{r.vaultKey}</span>.{r.vaultKey !== vaultKeyFor(r.id, r.signIn) ? ' Anything else that uses this stored secret gets the new token too.' : ''}</span>
            </div>
          ) : <PublicKeyCard repo={r} check={check} blocked={blocked} onTest={test} />}
          {token ? (
            <div className="col-4">
              <span className="t-label">Access</span>
              <div role="status"><RepoCheckResult repo={r} state={check} /></div>
              <span className="hint" id="rpCheckHint">{blocked ?? (check ? '' : 'Test access checks that Seal, on the machine it runs on, can read this repository with the saved token.')}</span>
            </div>
          ) : null}
        </div>
      </div>
      {drift === 'changed' ? <ChangedElsewhere what="repository" onKeepMine={() => setBase(r)} onTakeTheirs={() => { setBase(r); edit(formOfRepo(r)) }} /> : null}
      <SaveFailed state={saving} at={at} />
      <SaveFailed state={removing} at={at} title="The repository was not removed" revert={false} />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {drift === 'changed' ? <ChooseVersion />
            : saving.phase === 'pending' || saving.phase === 'unknown' || (saving.phase === 'done' && !changed)
            ? <SaveStatus state={saving} at={at} what="the change" />
            : <span className="hint">{problem ?? (changed ? 'Nothing is stored until you press Save changes.' : '')}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={!changed || problem !== null || drift === 'changed' || saving.phase === 'pending'} onClick={() => void save.start({ f: form, from: base })}>Save changes</button>
        {changed ? <button type="button" className="btn" onClick={() => edit(formOfRepo(r))}>Revert</button> : null}
        {token ? <button type="button" className="btn" disabled={blocked !== null || check?.phase === 'checking'} aria-describedby="rpCheckHint" onClick={test}>Test access</button> : null}
        <button type="button" className="btn btn-danger push" onClick={() => setAsking(true)}>Remove repository</button>
      </div>
      {switching ? <ChangeSignIn repo={r} page={page} onClose={() => setSwitching(false)} /> : null}
      {asking ? (
        <ConfirmDialog title={<>Remove {r.id}?</>} confirm="Remove repository" busy={removing.phase === 'pending'}
          onConfirm={() => void remove.start(undefined)} onCancel={() => setAsking(false)}>
          <p className="muted">Seal forgets this repository. Other repositories are not touched.</p>
          <ul className="muted" style={{ paddingLeft: 20 }}>
            {token
              ? <li>The access token stays in the vault as the secret <span className="mono">{r.vaultKey}</span>. Delete it under Secrets if nothing else uses it.</li>
              : <li>Its deploy key is deleted. Remove the key on GitHub too: it stays listed there until you delete it.</li>}
            <li>This cannot be undone. To use the repository again, add it again.</li>
          </ul>
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
