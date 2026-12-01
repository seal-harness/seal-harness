import { useEffect, useState, type ClipboardEvent } from 'react'
import { createAction } from '../../core/actions/runner'
import { emptyNewRepo, HOSTS, idTaken, newRepoId, newRepoProblem, repoIdFor, splitAddress, type NewRepoForm, type ReposPage } from '../../core/settings/repos'
import { usePorts, useStore } from '../bind/core'
import { SaveFailed, SaveStatus } from './results'
import { SignInOptions } from './SignInOptions'
import { BackToList } from './steps'

/** The Add repository form. A token typed here goes to Seal once and is kept nowhere else. */
export function NewRepositoryEditor({ page, onTyped, onCancel }: { page: ReposPage; onTyped: (typed: boolean) => void; onCancel: () => void }) {
  const ports = usePorts()
  const repos = useStore(page.list).data ?? []
  const secrets = useStore(page.secretNames)
  useEffect(() => page.loadSecretNames(), [page])
  const [form, setForm] = useState<NewRepoForm>(emptyNewRepo)
  const [at, setAt] = useState(0)
  const [create] = useState(() => createAction(async (f: NewRepoForm) => {
    const r = await page.create(f)
    setAt(ports.clock.now())
    if (r.ok) onTyped(false)
    return r
  }))
  const state = useStore(create)
  const edit = (f: NewRepoForm) => { setForm(f); onTyped(f.owner !== '' || f.name !== '' || f.token !== '' || f.username !== '' || f.id !== null || f.secret !== '') }
  /** Pasting a full address into either part fills in all of them. */
  const paste = (e: ClipboardEvent<HTMLInputElement>) => {
    const a = splitAddress(e.clipboardData.getData('text'))
    if (!a || !(HOSTS as readonly string[]).includes(a.host)) return
    e.preventDefault()
    edit({ ...form, host: a.host, owner: a.owner, name: a.name })
  }
  const problem = newRepoProblem(form, repos)
  const token = form.signIn !== 'deploy_key'
  const id = newRepoId(form, repos)
  // The name in Seal is asked for only when the repository name alone is already used, or once typed.
  const askId = form.name.trim() !== '' && (form.id !== null || idTaken(form, repos))
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">Add a repository</h2>
        <span className="t-meta">Nothing is added until you press Add repository</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="row-16" style={{ alignItems: 'flex-start' }}>
            <div className="field" style={{ width: 160 }}>
              <label htmlFor="nHost">Host</label>
              <select id="nHost" className="select" value={form.host} onChange={(e) => edit({ ...form, host: e.target.value })}>
                {HOSTS.map((h) => <option key={h}>{h}</option>)}
              </select>
            </div>
            <div className="field grow"><label htmlFor="nOwner">Owner</label><input id="nOwner" className="input" type="text" autoComplete="off" spellCheck={false} value={form.owner} onPaste={paste} onChange={(e) => edit({ ...form, owner: e.target.value })} /></div>
            <div className="field grow"><label htmlFor="nRepo">Repository</label><input id="nRepo" className="input" type="text" autoComplete="off" spellCheck={false} value={form.name} onPaste={paste} onChange={(e) => edit({ ...form, name: e.target.value })} /></div>
          </div>
          <span className="hint">Pasting a full address fills in all three.{!askId && form.name.trim() && repoIdFor(form.name) !== form.name.trim() ? ` Seal calls it ${repoIdFor(form.name)}.` : ''}</span>
          {askId ? (
            <div className="field">
              <label htmlFor="nId">Name in Seal</label>
              <input id="nId" className="input mono" type="text" autoComplete="off" spellCheck={false} value={form.id ?? id} onChange={(e) => edit({ ...form, id: e.target.value })} aria-describedby="nIdHint" />
              <span className="hint" id="nIdHint">{idTaken(form, repos) ? `A repository called ${repoIdFor(form.name)} is already set up, so this one needs another name in Seal. ` : ''}Letters, digits, dashes and underscores; it can't be changed later.</span>
            </div>
          ) : null}
          <SignInOptions id="nSign" value={form.signIn} onChange={(signIn) => edit({ ...form, signIn })} />
          {form.signIn === 'machine_user' ? (
            <div className="field"><label htmlFor="nUser">Bot account</label><input id="nUser" className="input" type="text" autoComplete="off" spellCheck={false} value={form.username} onChange={(e) => edit({ ...form, username: e.target.value })} /></div>
          ) : null}
          {token && secrets.length > 0 ? (
            <div className="field">
              <label htmlFor="nSecret">Token</label>
              <select id="nSecret" className="select" value={form.secret} onChange={(e) => edit({ ...form, secret: e.target.value })} aria-describedby="nSecretHint">
                <option value="">Paste a new token</option>
                {secrets.map((n) => <option key={n} value={n}>Use the stored secret {n}</option>)}
              </select>
              <span className="hint" id="nSecretHint">A token already in the vault can be used by several repositories, so it is not stored twice.</span>
            </div>
          ) : null}
          {token && form.secret === '' ? (
            <div className="field">
              <label htmlFor="nToken">Access token</label>
              <input id="nToken" className="input" type="password" autoComplete="new-password" spellCheck={false} value={form.token} onChange={(e) => edit({ ...form, token: e.target.value })} aria-describedby="nTokenHint" />
              <span className="hint" id="nTokenHint">Stored in the vault and never shown again. It needs permission to read, and to write if agents push, this repository. Seal signs in over HTTPS.</span>
            </div>
          ) : token ? (
            <span className="hint">Seal signs in over HTTPS with the token stored as {form.secret}. It needs permission to read, and to write if agents push, this repository.</span>
          ) : (
            <span className="hint">Seal makes the key and shows its public half after the repository is created. Seal signs in over SSH. Allow write access only if agents need to push.</span>
          )}
        </div>
      </div>
      <SaveFailed state={state} at={at} title="The repository was not created" revert={false} />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {state.phase === 'pending' || state.phase === 'unknown' ? <SaveStatus state={state} at={at} what="the repository" />
            : <span className="hint" id="nWhy">{problem ?? 'Nothing is stored until you press Add repository.'}</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={problem !== null || state.phase === 'pending'} aria-describedby="nWhy" onClick={() => void create.start(form)}>Add repository</button>
        <button type="button" className="btn" onClick={onCancel}>Cancel</button>
      </div>
    </div>
  )
}
