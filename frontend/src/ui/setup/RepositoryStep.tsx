import { useState, type ClipboardEvent } from 'react'
import type { SetupStep } from '../../core/api/setup'
import type { RepoStepState } from '../../core/setup/flow'
import { vaultClosedIn } from '../../core/setup/flow'
import {
  HOSTS, checkFailureSentence, checkPassDetail, emptyNewRepo, repoIdFor, splitAddress,
  tokenNameProblem, wizardRepoProblem, type NewRepoForm,
} from '../../core/settings/repos'
import { BusyLabel, Details, FailCard, Frame, Heading, Notice, type RailStep } from './parts'
import { progress } from './rail'

/** The name a token is kept under unless the person chooses another. A plain
 *  handle, not derived from the repository: it is meant to be reused. */
const DEFAULT_TOKEN_NAME = 'github-pat'

/** The wizard's Add form: a PAT and the name it is kept under. */
const emptyWizardRepo = (): NewRepoForm => ({ ...emptyNewRepo(), signIn: 'pat', secret: DEFAULT_TOKEN_NAME })

/** Why a failed request cannot be retried with one button, from its stage. */
function stageCopy(stage: 'add' | 'replace' | 'check'): { title: string; body: string } {
  switch (stage) {
    case 'add':
      return { title: 'The repository was not added', body: 'Nothing was stored, so you can fix the fields and try again.' }
    case 'replace':
      return { title: 'The new token was not saved', body: 'The one stored before is still in place, so nothing that uses it has changed.' }
    case 'check':
      return { title: 'The check did not answer', body: 'The repository is registered. Seal could not reach it to see whether it can read it.' }
  }
}

/** What to do about a failed request: reopening the vault is sometimes the fix. */
function VaultClosed({ closed, onReopen }: { closed: 'locked' | 'missing'; onReopen?: () => void }) {
  return (
    <div className="row-12">
      <span className="muted grow">
        {closed === 'missing'
          ? 'There is no vault to keep the token in yet. Go back to step 2 and create one.'
          : 'The vault is locked, so Seal could not store the token. Reopening changes nothing in it.'}
      </span>
      {closed === 'locked'
        ? <button type="button" className="btn btn-sm btn-primary" onClick={onReopen}>Reopen the vault</button>
        : null}
    </div>
  )
}

export function RepositoryStep({ rail, step, state, onAdd, onCheck, onReplace, onNext, onSkip, onAddAnother, onReopen }: {
  rail: RailStep[]
  /** The server's row: an unreadable registry is a card, not a form that would
   *  fail on submit. */
  step: SetupStep | undefined
  state: RepoStepState
  onAdd: (form: NewRepoForm) => void
  onCheck: () => void
  onReplace: (token: string) => void
  onNext: () => void
  onSkip: () => void
  /** Another repository after this one: back to an empty form. The wizard may
   *  end with none, one, or several. */
  onAddAnother: () => void
  /** Reopen the vault, when a token could not be stored because it is locked. */
  onReopen?: () => void
}) {
  const [form, setForm] = useState<NewRepoForm>(emptyWizardRepo)
  const [token, setToken] = useState('')
  const problem = wizardRepoProblem(form)
  const nameProblem = form.secret === '' ? null : tokenNameProblem(form.secret)
  const working = state.phase === 'adding'
  const unreadable = step?.code === 'repositories_unreadable'
  const replaceProblem = token.trim() ? null : 'Add the new token.'

  /** Pasting a whole address fills in all of its parts. */
  const paste = (e: ClipboardEvent<HTMLInputElement>) => {
    const a = splitAddress(e.clipboardData.getData('text'))
    if (!a || !(HOSTS as readonly string[]).includes(a.host)) return
    e.preventDefault()
    setForm({ ...form, host: a.host, owner: a.owner, name: a.name })
  }

  const add = () => {
    onAdd(form)
    // The token leaves the page as soon as it is sent.
    setForm({ ...form, token: '' })
  }
  const replace = () => {
    onReplace(token)
    setToken('')
  }

  // Every state's body sits in the same card, so the step reads the same way
  // whether it is empty, adding, added or failed.
  const body = () => {
    if (unreadable) {
      return (
        <Notice title="Seal could not read its list of repositories">
          <p className="muted">{step?.detail ?? 'The list of repositories could not be read.'}</p>
          <div className="row-12">
            <button type="button" className="btn btn-sm" onClick={onCheck}>Check again</button>
          </div>
        </Notice>
      )
    }
    if (state.phase === 'failed') {
      const copy = stageCopy(state.stage)
      const closed = vaultClosedIn(state.error)
      return (
        <FailCard
          title={copy.title}
          details={{ summary: `1 request, ${state.error.status ? `answered with HTTP ${state.error.status}` : 'no answer'}: ${state.error.message}`, lines: [state.error.message] }}
          actions={
            <>
              {closed ? <VaultClosed closed={closed} onReopen={onReopen} /> : null}
              {state.stage === 'check'
                ? <button type="button" className="btn btn-sm btn-primary" onClick={onCheck}>Check again</button>
                : <button type="button" className="btn btn-sm btn-primary" onClick={() => onAdd(form)}>Try again</button>}
            </>
          }
        >
          <div className="muted">{copy.body}</div>
        </FailCard>
      )
    }
    if (state.phase === 'adding') {
      return (
        <>
          <div className="card card-pad col" aria-live="polite">
            <div className="row-12"><span className="spin" aria-hidden="true" /><span className="t-head">Adding the repository…</span></div>
            <div className="hint" style={{ marginLeft: 28 }}>The token goes to the vault, then Seal asks github.com whether it can read the repository.</div>
          </div>
          <AddForm form={form} setForm={setForm} onPaste={paste} nameProblem={nameProblem} working />
        </>
      )
    }
    if (state.phase === 'added') {
      return (
        <>
          <CheckLine repo={state.repo} check={state.check} onCheck={onCheck} />
          {state.check.phase === 'done' && !state.check.result.ok ? (
            <div className="field">
              <label htmlFor="repo-new-token">New access token</label>
              <div className="row-12">
                <input id="repo-new-token" type="password" autoComplete="new-password" spellCheck={false} className="input grow" value={token} onChange={(e) => setToken(e.target.value)} />
                <button type="button" className="btn btn-primary" disabled={replaceProblem !== null || working} onClick={replace}>
                  <BusyLabel busy={working} idle="Replace the token" working="Saving…" />
                </button>
              </div>
              <span className="hint">
                Saved under <span className="mono">{state.repo.vaultKey}</span>, so every repository using that name follows the new token.
              </span>
            </div>
          ) : null}
        </>
      )
    }
    return <AddForm form={form} setForm={setForm} onPaste={paste} nameProblem={nameProblem} working={working} />
  }

  const canContinue = state.phase === 'added'
  const failedCheck = state.phase === 'added' && state.check.phase !== 'checking'
    && (state.check.phase === 'failed' || !state.check.result.ok)

  return (
    <Frame
      subtitle="First-run setup"
      steps={rail}
      foot={
        <>
          {canContinue ? <button type="button" className="btn btn-primary" onClick={onNext}>Continue</button> : null}
          {!canContinue && !unreadable ? (
            <button type="button" className="btn btn-primary" disabled={problem !== null || working} aria-describedby={problem !== null && problem === nameProblem ? 'repo-secret-error' : 'repo-why'} onClick={add}>
              <BusyLabel busy={working} idle="Add repository" working="Adding…" />
            </button>
          ) : null}
          {canContinue && !failedCheck ? (
            <button type="button" className="btn" onClick={() => { setForm(emptyWizardRepo()); onAddAnother() }}>
              Add another repository
            </button>
          ) : null}
          {failedCheck ? (
            <button type="button" className="btn btn-quiet push" title="Sessions that use this repository will fail until it is fixed." onClick={onNext}>
              Continue anyway
            </button>
          ) : null}
          {/* The step is optional, so no state may be a dead end. */}
          <button type="button" className={canContinue || failedCheck ? 'btn' : 'btn btn-quiet push'} disabled={working} onClick={onSkip}>Not now</button>
        </>
      }
    >
      <Heading eyebrow="Step 5 of 5" progress={progress(5, failedCheck)} title="Add a repository">
        Seal can clone a GitHub repository into a session's working directory. Optional: you can add one later in Settings.
      </Heading>
      <div className="onb-content">
        {body()}
        {state.phase === 'idle' && !unreadable ? (
          <span className="hint" id="repo-why">
            {problem !== null && problem !== nameProblem ? problem : 'Nothing is added until you press Add repository.'}
          </span>
        ) : null}
        <Details
          summary={state.phase === 'idle' ? 'What will be sent. Nothing is sent until you press Add repository.' : 'Where the token is kept'}
          lines={[
            'POST /api/repos: store the token in the vault under the name you chose, then register the repository',
            'POST /api/repos/:id/check: ask github.com whether Seal can read it; nothing is spent',
            'The token is never shown again, and never written to a config file',
          ]}
        />
      </div>
    </Frame>
  )
}

function AddForm({ form, setForm, onPaste, nameProblem, working }: {
  form: NewRepoForm
  setForm: (f: NewRepoForm) => void
  onPaste: (e: ClipboardEvent<HTMLInputElement>) => void
  nameProblem: string | null
  working: boolean
}) {
  const id = form.id ?? repoIdFor(form.name)
  return (
    <>
      <div className="field">
        <label htmlFor="repo-owner">Owner</label>
        <input id="repo-owner" className="input" value={form.owner} disabled={working} onPaste={onPaste} onChange={(e) => setForm({ ...form, owner: e.target.value })} />
        <span className="hint">The person or organisation on github.com. Pasting a whole address fills every part.</span>
      </div>
      <div className="field">
        <label htmlFor="repo-name">Repository</label>
        <input id="repo-name" className="input" value={form.name} disabled={working} onPaste={onPaste} onChange={(e) => setForm({ ...form, name: e.target.value })} />
      </div>
      <div className="field">
        <label htmlFor="repo-id">Name in Seal</label>
        <input id="repo-id" className="input mono" value={form.id ?? id} disabled={working} placeholder={id}
          onChange={(e) => setForm({ ...form, id: e.target.value })} />
        <span className="hint">What Seal calls this repository. It may not be changed later.</span>
      </div>
      <div className="field">
        <label htmlFor="repo-token">Access token</label>
        <input id="repo-token" type="password" autoComplete="new-password" spellCheck={false} className="input" value={form.token} disabled={working}
          onChange={(e) => setForm({ ...form, token: e.target.value })} />
        <span className="hint">A GitHub personal access token. It is hidden as you type, and never shown again.</span>
      </div>
      <div className="field">
        <label htmlFor="repo-secret">Token name</label>
        <input id="repo-secret" className={`input mono${nameProblem ? ' is-bad' : ''}`} value={form.secret} disabled={working}
          aria-invalid={nameProblem ? true : undefined} aria-describedby={nameProblem ? 'repo-secret-error' : 'repo-secret-hint'}
          onChange={(e) => setForm({ ...form, secret: e.target.value })} />
        {nameProblem
          ? <span className="field-error" id="repo-secret-error">{nameProblem}</span>
          : <span className="hint" id="repo-secret-hint">Letters, digits, dashes and underscores. Saved under this name, so another repository can use it later.</span>}
      </div>
    </>
  )
}

/** The access check's line: what Seal found, said in the words the Settings
 *  page uses, and announced when it arrives. */
function CheckLine({ repo, check, onCheck }: { repo: { url: string; id: string; vaultKey: string }; check: import('../../core/settings/repos').RepoCheckState; onCheck: () => void }) {
  if (check.phase === 'checking') {
    return <span className="result is-working" role="status"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Checking whether Seal can read it…</span>
  }
  if (check.phase === 'failed') {
    const why = vaultClosedIn(check.error) ? 'the vault is locked, so Seal could not use the saved token.' : check.error.message
    return (
      <Notice title="Not checked" live>
        <p className="muted">{why}</p>
        <div className="row-12"><button type="button" className="btn btn-sm" onClick={onCheck}>Check again</button></div>
      </Notice>
    )
  }
  const r = check.result
  if (r.ok) {
    return (
      <span className="row-12" role="status">
        <span className="result">Seal can read this repository</span>
        <span className="t-meta nowrap">{checkPassDetail(r)}</span>
      </span>
    )
  }
  return (
    <Notice title="Seal could not read this repository" live>
      <p className="muted">{checkFailureSentence(r.cause, { id: repo.id, url: repo.url, vaultKey: repo.vaultKey } as never)}</p>
      <div className="row-12"><button type="button" className="btn btn-sm" onClick={onCheck}>Check again</button></div>
    </Notice>
  )
}
