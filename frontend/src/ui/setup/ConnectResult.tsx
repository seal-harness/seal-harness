import { useState } from 'react'
import type { ProviderCard } from '../../core/api/setup'
import { vaultClosed, type ConnectState } from '../../core/setup/flow'
import { testFailureSentence } from '../../core/settings/providers'
import { CheckIcon, Details, FailCard, Notice, Tries, WarnIcon } from './parts'
import { ReportButton } from './ReportButton'

const STAGE = {
  save: 'The provider was not saved',
  default: 'The provider was saved but not made the default',
  test: 'The test could not run',
} as const

const STAGE_REQUEST = {
  save: () => 'POST /api/providers',
  default: () => 'PUT /api/providers/default',
  test: (name: string) => `POST /api/providers/${name}/test`,
} as const

/** How a failed test is shown: each cause with its own screen, else the general card. */
export type TestOutcome = 'key-rejected' | 'unreachable' | 'rate-limited' | 'other'

export function testOutcome(state: ConnectState): TestOutcome | null {
  if (state.phase !== 'test-failed') return null
  switch (state.cause) {
    case 'provider-key-rejected': return 'key-rejected'
    case 'provider-unreachable':
    case 'provider-timeout': return 'unreachable'
    case 'provider-rate-limited': return 'rate-limited'
    default: return 'other'
  }
}

/** The rail's line for a failed connect step, or false when nothing failed. */
export function connectFailed(state: ConnectState, label: string): string | false {
  const closed = vaultClosed(state)
  if (closed) return closed === 'locked' ? 'Key not saved (vault locked)' : 'Key not saved (no vault)'
  switch (testOutcome(state)) {
    case 'key-rejected': return 'Key rejected'
    case 'unreachable': return `${state.phase === 'test-failed' && state.saved ? 'Key saved · ' : ''}no answer from ${label}`
    case 'rate-limited': return false
    case 'other': return 'Needs attention'
    default: return state.phase === 'failed' ? 'Needs attention' : false
  }
}

/**
 * The default model, chosen from the models the provider listed. Nothing
 * changes until "Use this model"; a name the provider did not list stays as it is.
 */
function ChooseModel({ current, listed, onChoose }: { current: string | null; listed: string[]; onChoose: (model: string) => Promise<boolean> }) {
  const options = current && !listed.includes(current) ? [current, ...listed] : listed
  const [pick, setPick] = useState(current ?? listed[0] ?? '')
  const [phase, setPhase] = useState<'idle' | 'saving' | 'failed'>('idle')
  const use = async () => {
    setPhase('saving')
    setPhase((await onChoose(pick)) ? 'idle' : 'failed')
  }
  return (
    <div className="card-row">
      <label className="faint nowrap" htmlFor="connect-model">Model for new sessions</label>
      <select id="connect-model" className="select mono" value={pick} disabled={phase === 'saving'} onChange={(e) => { setPick(e.target.value); setPhase('idle') }}>
        {options.map((m) => <option key={m} value={m}>{m}</option>)}
      </select>
      {pick === current
        ? <span className="muted">used for new sessions</span>
        : <button type="button" className="btn btn-sm" disabled={phase === 'saving' || !pick} onClick={() => void use()}>Use this model</button>}
      {phase === 'failed' ? <span className="warn">Not changed. Try again.</span> : null}
    </div>
  )
}

const reportNote = <span className="hint">You see the report before it is copied.</span>

/** Progress, success or failure of saving and testing the provider. */
export function ConnectResult({ label, card, state, name, onToVault, onTestAgain, onChooseModel }: {
  label: string
  card: ProviderCard
  state: ConnectState
  /** The name the provider is saved under. */
  name: string
  onToVault: () => void
  onTestAgain: () => void
  /** Make a listed model the default; resolves to whether that worked. */
  onChooseModel?: (model: string) => Promise<boolean>
}) {
  const testRequest = `POST /api/providers/${name}/test`
  // Ollama on this machine needs no key, so its pass says nothing about one.
  const keyless = card.id === 'ollama'
  const closed = vaultClosed(state)
  if (closed && state.phase === 'failed') {
    const report = <ReportButton facts={{ step: 'connect', request: 'POST /api/providers', status: state.error.status, code: state.error.code ?? null, provider: card.id, at: state.at }} />
    return closed === 'locked' ? (
      <FailCard title="The vault is locked, so the key was not saved"
        details={{ summary: 'The save request was refused because the vault is locked. No test was run.', lines: [`POST /api/providers → ${state.error.status ?? 'no answer'}`] }}
        actions={<>{report}<button type="button" className="btn btn-sm" onClick={onToVault}>Go back to step 2</button>{reportNote}</>}>
        <div>The vault is the encrypted file from step 2 that holds your API keys. Seal could not open it, which usually happens after a restart. The key you typed was not stored anywhere, and nothing was sent to {label}.</div>
        <Tries>
          <li>Reopen the vault with the button below, then paste the key again.</li>
          <li>If the vault cannot be reopened, its file may be missing. Go back to step 2 and create it again.</li>
        </Tries>
      </FailCard>
    ) : (
      <FailCard title="There is no vault, so the key was not saved"
        details={{ summary: 'The save request was refused because there is no vault file. No test was run.', lines: [`POST /api/providers → ${state.error.status ?? 'no answer'}`] }}
        actions={<>{report}<button type="button" className="btn btn-sm btn-primary" onClick={onToVault}>Go back to step 2</button>{reportNote}</>}>
        <div>The vault is the encrypted file from step 2 that holds your API keys. Seal could not find it. The key you typed was not stored anywhere, and nothing was sent to {label}.</div>
        <Tries><li>Go back to step 2 and create the vault, then paste the key again.</li></Tries>
      </FailCard>
    )
  }
  const outcome = testOutcome(state)
  if (state.phase === 'test-failed' && outcome !== 'other') {
    const report = <ReportButton facts={{ step: 'connect', request: testRequest, code: state.cause, provider: card.id, at: state.at }} />
    if (outcome === 'key-rejected') {
      return (
        <FailCard title={`${label} rejected this key`} meta="Setup is not finished yet"
          details={{ summary: 'The test request was refused: the key was not accepted', lines: [`${testRequest} → key rejected`] }}
          actions={<>{report}{reportNote}</>}>
          <Tries>
            <li>Paste the key again. A missing last character is the usual cause.</li>
            <li>Check the key has not been revoked, or create a new one with {label}.</li>
          </Tries>
        </FailCard>
      )
    }
    if (outcome === 'unreachable') {
      return (
        <FailCard title={`Could not reach ${label}`} meta="Setup is not finished yet"
          details={{ summary: state.cause === 'provider-timeout' ? 'The test request got no answer in time' : `The test request could not reach ${label}`, lines: [`${testRequest} → ${state.cause === 'provider-timeout' ? 'no answer in time' : 'not reachable'}`] }}
          actions={<>{report}{reportNote}</>}>
          <div>{state.saved ? `Your key was saved and was not rejected. Seal got no answer from ${label}, so the key is still untested.` : `Seal got no answer from ${label}.`}</div>
          <Tries>
            <li>Check that the machine Seal runs on is online and can reach {label}.</li>
            <li>Behind a proxy or firewall? Allow outgoing HTTPS from that machine to {label}.</li>
            <li>If {label} reports an outage, try again later.</li>
          </Tries>
        </FailCard>
      )
    }
    return (
      <>
        <Notice title={state.saved ? 'The key is saved but untested' : `${label} is set up but untested`}>
          <div>{label} answered &quot;too many requests&quot;, so Seal couldn&apos;t tell whether the key works. Limits like this often clear within a few minutes.</div>
        </Notice>
        <div className="row-12">
          <button type="button" className="btn btn-sm" onClick={onTestAgain}>Test again</button>
          <span className="hint">Wait a minute or two first; testing again too soon gets the same answer.</span>
        </div>
        <div className="card"><Details inCard summary={`${state.saved ? 'The key was saved; t' : 'T'}he test was answered with "too many requests"`} lines={[`${testRequest} → too many requests`]} /></div>
      </>
    )
  }
  switch (state.phase) {
    case 'saving':
    case 'testing':
      return (
        <div className="card" role="status" aria-live="polite">
          <div className="card-row">
            {state.phase === 'saving'
              ? <span style={{ width: 20, display: 'flex', justifyContent: 'center', flexShrink: 0 }}><span className="spin" aria-hidden="true" /></span>
              : <span className="mark mark-ok"><CheckIcon /></span>}
            <span className={state.phase === 'saving' ? undefined : 'strong'}>{state.phase === 'saving' ? 'Saving…' : 'Saved'}</span>
            <span className="t-meta push">{state.phase === 'saving' ? '' : 'Done'}</span>
          </div>
          <div className="card-row">
            {state.phase === 'testing' ? <span style={{ width: 20, display: 'flex', justifyContent: 'center', flexShrink: 0 }}><span className="spin" aria-hidden="true" /></span> : <span style={{ width: 20 }} />}
            <span className={state.phase === 'testing' ? undefined : 'muted'}>Asking {label} for your model list…</span>
          </div>
        </div>
      )
    case 'connected':
      if (!state.verified) {
        return (
          <div className="card" role="status" aria-live="polite">
            <div className="card-row">
              <span className="mark mark-warn"><WarnIcon /></span>
              <span className="t-head">Saved, not checked</span>
            </div>
            <div className="card-row"><span className="muted">Seal sent no request to {label} for this check, so it can't tell whether the key works. The first session will show it.</span></div>
            {card.default_model ? (
              <div className="card-row"><span className="faint">Default model</span><span className="code">{card.default_model}</span><span className="muted">used for new sessions</span></div>
            ) : null}
          </div>
        )
      }
      return (
        <div className="okcard" role="status" aria-live="polite">
          <div className="okcard-head">
            <span className="mark mark-ok"><CheckIcon /></span>
            <span className="t-head">Connected to {label}</span>
            <span className="muted push">{state.models !== null ? `${state.models} ${state.models === 1 ? 'model' : 'models'} available · ` : ''}{state.latencyMs !== null ? `${state.latencyMs} ms · ` : ''}no tokens spent</span>
          </div>
          {onChooseModel && state.modelNames.length > 0 ? (
            <ChooseModel current={card.default_model} listed={state.modelNames} onChoose={onChooseModel} />
          ) : card.default_model ? (
            <div className="card-row"><span className="faint">Default model</span><span className="code">{card.default_model}</span><span className="muted">used for new sessions</span></div>
          ) : null}
          <Details inCard summary={keyless ? `Seal asked ${label} for its model list` : `Seal asked ${label} for its model list, and checked the saved key`} lines={[
            ...(state.latencyMs !== null ? [`Response time: ${state.latencyMs} ms`] : []),
            ...(state.models !== null ? [`Models listed: ${state.models}`] : []),
            keyless ? 'Key checked: none needed' : 'Key checked: yes',
          ]} />
        </div>
      )
    case 'test-failed':
      return (
        <FailCard title={`${label} did not pass the test`} meta="Setup is not finished yet"
          details={{ summary: `The test answered: ${testFailureSentence(state.cause)}`, lines: [`${testRequest} → did not pass`, testFailureSentence(state.cause)] }}
          actions={<><ReportButton facts={{ step: 'connect', request: testRequest, code: state.cause, provider: card.id, at: state.at }} />{reportNote}</>}>
          {state.saved ? <div>The settings were saved, but Seal could not list models with them.</div> : null}
          <Tries>
            <li>Paste the key again. A missing last character is the usual cause.</li>
            <li>Check the key has not been revoked, and that the machine Seal runs on can reach {label}.</li>
            <li>If {label} reports too many requests or an outage, wait a few minutes and test again.</li>
          </Tries>
        </FailCard>
      )
    case 'failed':
      return (
        <FailCard title={STAGE[state.stage]} meta="Setup is not finished yet"
          details={{ summary: state.error.status ? `The request was answered with HTTP ${state.error.status}` : 'The request got no answer', lines: [state.error.message, ...(state.error.hint ? [state.error.hint] : [])] }}
          actions={<><ReportButton facts={{ step: 'connect', request: STAGE_REQUEST[state.stage](name), status: state.error.status, code: state.error.code ?? null, provider: card.id, at: state.at }} />{reportNote}</>}>
          <div>{state.error.kind === 'unknown' ? 'Seal did not answer in time; the step may or may not have happened.' : state.error.message}</div>
          {state.error.hint ? <div className="muted">{state.error.hint}</div> : null}
        </FailCard>
      )
    default:
      return null
  }
}
