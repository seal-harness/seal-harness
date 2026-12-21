import { useState } from 'react'
import type { Repo } from '../../core/api/repos'
import type { ProviderCard, SetupState } from '../../core/api/setup'
import type { ConnectState } from '../../core/setup/flow'
import { stepOf, unknownSteps } from '../../core/setup/flow'
import type { Resource } from '../../core/resources/resource'
import { BusyLabel, CheckIcon, CrossIcon, Frame, Heading, WarnIcon, type RailStep } from './parts'
import { providerName } from './providers'

type RowState = 'ok' | 'warn' | 'bad' | 'none'
type Row = { name: string; text: string; state: RowState; fix?: () => void; required?: boolean }

const plain = (s: string | null | undefined) => (s ?? '').replace(/`/g, '')

/** The provider's line, from its last test only; "too many requests" is never a pass. */
function providerRow(card: ProviderCard, connect: ConnectState): Pick<Row, 'text' | 'state'> {
  const name = providerName(card)
  switch (connect.phase) {
    case 'connected':
      if (!connect.verified) return { state: 'warn', text: `${name} is saved, not checked` }
      return { state: 'ok', text: `${name} answered${connect.latencyMs !== null ? ` in ${connect.latencyMs} ms` : ''}${connect.models !== null ? ` with ${connect.models} ${connect.models === 1 ? 'model' : 'models'}` : ''}` }
    case 'test-failed':
      switch (connect.cause) {
        case 'provider-key-rejected': return { state: 'bad', text: `${name} did not accept the key` }
        case 'provider-unreachable':
        case 'provider-timeout': return { state: 'bad', text: `${name} did not answer` }
        case 'provider-rate-limited': return { state: 'warn', text: `${name} is saved, not tested: it answered "too many requests"` }
        default: return { state: 'bad', text: `${name} did not pass the test` }
      }
    case 'failed':
      return { state: 'bad', text: `${name} could not be set up: a request failed` }
    default:
      return { state: 'warn', text: `${name} is saved, not checked` }
  }
}

function vaultRow(data: SetupState): Pick<Row, 'text' | 'state'> {
  const vault = stepOf(data, 'vault')
  if (vault?.status === 'ready') return { state: 'ok', text: `Open. ${plain(vault.detail)}` }
  if (vault?.code === 'vault_locked' || vault?.code === 'vault_not_open') return { state: 'bad', text: 'Locked. Reopen it so Seal can use your keys.' }
  return { state: 'bad', text: 'Not ready' }
}

function rows(data: SetupState, isProtected: boolean, card: ProviderCard | undefined, connect: ConnectState, fix: { vault: () => void; provider: () => void; repo: () => void; machines: () => void }, repos: Resource<Repo[]>): Row[] {
  const provider = stepOf(data, 'provider')
  // Only a model chosen for the provider is named. The server's provider line names the model it falls
  // back to, which the provider may not have, so it is never shown as ready.
  const model = card?.default_model ?? null
  const vault = vaultRow(data)
  const list: Row[] = [
    { name: 'Access', state: isProtected ? 'ok' : 'warn', required: false, text: isProtected ? 'Passkey registered for this address' : 'Not protected: anyone who can reach this address can use Seal' },
    { name: 'Vault', ...vault, ...(vault.state === 'bad' ? { fix: fix.vault } : {}) },
  ]
  // Steps a newer Seal asks for that this page can't show: finished in the terminal.
  const others: Row[] = unknownSteps(data).map((st) => ({
    name: st.id, state: 'bad',
    text: `${plain(st.detail) || 'Seal reports a setup step this page does not know.'} Finish it in a terminal with seal tui, then check again.`,
  }))
  const repo = repoRow(repos, fix.repo)
  const machines = machineRow(data, fix.machines)
  if (!card) return [...list, machines, repo, { name: 'Provider', state: 'warn', text: plain(provider?.detail) || 'Not chosen' }, ...others]
  const p = providerRow(card, connect)
  return [
    ...list,
    ...others,
    { name: 'Provider', ...p, ...(p.state === 'bad' ? { fix: fix.provider } : {}) },
    model
      ? { name: 'Model', state: 'ok', required: false, text: `${model} is used for new sessions` }
      : { name: 'Model', state: 'warn', required: false, text: 'None chosen. Choose the model for new sessions in Settings, Providers.' },
    machines,
    repo,
  ]
}

/**
 * The optional machine row. A failed READ is a warning, never a failure: an
 * optional step must not make a finished setup read as incomplete. A skip is
 * `none`, as for Repository. Every state states the local-execution position.
 */
function machineRow(data: SetupState, onFix: () => void): Row {
  const local = data.hardened_build
    ? 'This build has no local executor: commands run only on machines you add.'
    : !data.local_execution_recorded
      ? 'Local execution is still allowed (not recorded).'
      : data.allow_localhost
        ? 'Commands may run on this machine and the machines you add.'
        : 'Commands run only on the machines you add.'
  if (data.machines_unreadable) {
    return { name: 'Machines', state: 'warn', required: false, text: `The machine list could not be read. ${local}`, fix: onFix }
  }
  if (data.machine_count > 0) {
    const n = data.machine_count === 1 ? '1 machine set up.' : `${data.machine_count} machines set up.`
    return { name: 'Machines', state: 'ok', required: false, text: `${n} ${local}` }
  }
  return { name: 'Machines', state: 'none', required: false, text: `None yet. You can add one in Settings, Machines. ${local}`, fix: onFix }
}

/**
 * The optional repository row. A failed *read* is not "none yet" — the gateway
 * answers 500 for a corrupt registry, so the two are told apart. A step the
 * person deliberately skipped is `none`: no marker, no pill, so a skip reads as
 * a skip rather than as something that needs a look.
 */
function repoRow(repos: Resource<Repo[]>, onFix: () => void): Row {
  const count = repos.data?.length ?? 0
  if (repos.phase === 'failed') return { name: 'Repository', state: 'bad', required: false, text: 'The repository list could not be read.', fix: onFix }
  if (count > 0) return { name: 'Repository', state: 'ok', required: false, text: 'Set up.' }
  return { name: 'Repository', state: 'none', required: false, text: 'None yet. You can add one in Settings, Repositories.', fix: onFix }
}

/**
 * Which of the five steps a check row belongs to. Access is step 1; Model
 * belongs to the provider step, because the model is chosen there.
 */
const ROW_STEP: Record<string, 1 | 2 | 3 | 4 | 5> = { Access: 1, Vault: 2, Provider: 3, Model: 3, Machines: 4, Repository: 5 }

/** The progress bar: five cells, a failing row marking the step it belongs to. */
function bar(bad: Row[]): ('on' | 'bad' | 'off')[] {
  const cells: ('on' | 'bad' | 'off')[] = ['on', 'on', 'on', 'on', 'on']
  for (const r of bad) cells[(ROW_STEP[r.name] ?? 1) - 1] = 'bad'
  return cells
}

const MARK = { ok: 'mark-ok', warn: 'mark-warn', bad: 'mark-bad', none: '' } as const
const PILL = { ok: 'pill-ok', warn: 'pill-warn', bad: 'pill-bad', none: '' } as const
const PILL_TEXT = { ok: 'Ready', warn: 'Check', bad: 'Needs attention', none: '' } as const
const MARK_LABEL = { ok: 'Passed', warn: 'Needs a look', bad: 'Failed', none: '' } as const

export function DoneStep({ rail, data, isProtected, card, connect, repos, onSend, onOpen, onCheckAgain, onFixVault, onFixProvider, onFixRepo, onFixMachines }: {
  rail: RailStep[]
  data: SetupState
  isProtected: boolean
  card: ProviderCard | undefined
  connect: ConnectState
  /** The registered repositories, as the repository step read them. */
  repos: Resource<Repo[]>
  onSend: (text: string) => Promise<string | null>
  onOpen: () => void
  onCheckAgain: () => void
  onFixVault: () => void
  onFixProvider: () => void
  onFixRepo: () => void
  onFixMachines: () => void
}) {
  const [text, setText] = useState('Say hello and list the tools you can use.')
  const [sending, setSending] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const list = rows(data, isProtected, card, connect, { vault: onFixVault, provider: onFixProvider, repo: onFixRepo, machines: onFixMachines }, repos)
  // A deliberate skip (`none`) is not a failure, and neither is a `warn` — a
  // throttled provider test is saved-not-tested by design. Only `bad` is.
  const allOk = data.required_complete && list.every((r) => r.state === 'ok' || r.state === 'none')
  const bad = list.filter((r) => r.state === 'bad')
  const passed = list.filter((r) => r.state === 'ok').length
  const checking = connect.phase === 'testing'
  const providerDown = card && bad.some((r) => r.name === 'Provider') ? providerName(card) : null
  const send = async () => {
    setSending(true)
    setError(null)
    const err = await onSend(text.trim())
    setSending(false)
    setError(err)
  }
  return (
    <Frame
      subtitle={data.required_complete ? 'Setup complete' : 'First-run setup'}
      steps={rail}
      foot={
        <>
          <button type="button" className="btn btn-primary" disabled={sending || !text.trim() || !data.required_complete} onClick={() => void send()}>
            <BusyLabel busy={sending} idle="Send first message" working="Sending…" />
          </button>
          <button type="button" className="btn" disabled={sending} onClick={onOpen}>Open Seal without sending</button>
          {providerDown ? <span className="hint push">Sending fails while {providerDown} is not working. Your message stays in the box.</span> : null}
        </>
      }
    >
      {bad.length ? (
        <Heading eyebrow={`${passed} of ${list.length} checks passed`} progress={bar(bad)} title="Seal Harness is almost ready">
          This is what Seal reports right now. Fix what needs attention, or finish setup and fix it later in Settings.
        </Heading>
      ) : (
        <Heading eyebrow={allOk ? 'All steps passed' : 'Setup finished'} eyebrowTone={allOk ? 'ok' : undefined} progress={bar([])} title="Seal Harness is ready">
          This is what Seal reports right now.
        </Heading>
      )}
      <div className="onb-content">
        <ul className="card" aria-label="Setup check" style={{ listStyle: 'none', margin: 0, padding: 0 }}>
          {list.map((r) => (
            <li key={r.name} className="card-row">
              {r.state === 'none'
                ? <span className="mark" aria-hidden="true" />
                : <span className={`mark ${MARK[r.state]}`} role="img" aria-label={MARK_LABEL[r.state]}>{r.state === 'ok' ? <CheckIcon /> : r.state === 'bad' ? <CrossIcon /> : <WarnIcon />}</span>}
              <span className="strong" style={{ width: 84, flexShrink: 0 }}>{r.name}</span>
              <span className="muted grow">{r.text}</span>
              {r.fix ? <button type="button" className="btn" onClick={r.fix}>Fix this</button> : null}
              {r.state === 'none' ? null : <span className={`pill ${PILL[r.state]}`}>{PILL_TEXT[r.state]}</span>}
            </li>
          ))}
        </ul>
        {bad.length ? (
          <div className="row-16">
            <span className="muted grow">Only what is marked Needs attention failed. You can finish setup now and fix it later in Settings.</span>
            <button type="button" className="btn" disabled={checking} onClick={onCheckAgain}>
              <BusyLabel busy={checking} idle="Check again" working="Checking…" />
            </button>
          </div>
        ) : null}
        <div className="field">
          <label htmlFor="first-message">Try it: your first message</label>
          <input id="first-message" type="text" className="input" value={text} onChange={(e) => setText(e.target.value)} />
          <span className="hint">You can edit it before sending. If the agent wants to run a command that needs approval, you see the request before anything runs.</span>
          {error ? <span className="field-error" role="alert">{error}</span> : null}
        </div>
      </div>
    </Frame>
  )
}
