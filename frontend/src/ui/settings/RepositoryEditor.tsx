import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Repo } from '../../core/api/repos'
import { formOfRepo, HOSTS, repoChanged, repoChangeProblem, repoDrift, repoOnReload, SIGN_IN, splitAddress, type RepoForm, type ReposPage } from '../../core/settings/repos'
import { usePorts, useStore } from '../bind/core'
import { ChangedElsewhere, ChooseVersion } from './ChangedElsewhere'
import { ConfirmDialog } from './ConfirmDialog'
import { PublicKeyCard } from './PublicKeyCard'
import { SaveFailed, SaveStatus } from './results'
import { SignInOptions } from './SignInOptions'
import { BackToList } from './steps'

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
  const address = splitAddress(r.url)
  const changed = repoChanged(r, form)
  const problem = repoChangeProblem(r, form)
  const token = r.signIn !== 'deploy_key'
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
          <SignInOptions id="rpSign" value={r.signIn} />
          {r.signIn === 'machine_user' ? (
            <div className="field"><label htmlFor="rpUser">Bot account</label><input id="rpUser" className="input" type="text" value={r.username ?? ''} readOnly /></div>
          ) : null}
          {token ? (
            <div className="field">
              <label htmlFor="rpToken">New access token</label>
              <input id="rpToken" className="input" type="password" autoComplete="new-password" spellCheck={false} value={form.token} onChange={(e) => edit({ ...form, token: e.target.value })} aria-describedby="rpTokenHint" />
              <span className="hint" id="rpTokenHint">The stored token is never shown. Typing a new one replaces it in the vault as <span className="mono">{r.vaultKey}</span>.</span>
            </div>
          ) : <PublicKeyCard repo={r} />}
        </div>
      </div>
      {drift === 'changed' ? <ChangedElsewhere what="repository" onKeepMine={() => setBase(r)} onTakeTheirs={() => { setBase(r); edit(formOfRepo(r)) }} /> : null}
      <SaveFailed state={saving} at={at} />
      <SaveFailed state={removing} at={at} title="The repository was not removed" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {drift === 'changed' ? <ChooseVersion />
            : saving.phase === 'pending' || saving.phase === 'unknown' || (saving.phase === 'done' && !changed)
            ? <SaveStatus state={saving} at={at} what="the change" />
            : <span className="hint">{problem ?? (changed ? 'Nothing is stored until you press Save changes.' : '')}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={!changed || problem !== null || drift === 'changed' || saving.phase === 'pending'} onClick={() => void save.start({ f: form, from: base })}>Save changes</button>
        {changed ? <button type="button" className="btn" onClick={() => edit(formOfRepo(r))}>Revert</button> : null}
        <button type="button" className="btn btn-danger push" onClick={() => setAsking(true)}>Remove repository</button>
      </div>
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
