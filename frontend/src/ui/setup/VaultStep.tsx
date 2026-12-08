import { useState } from 'react'
import type { RecoveryKeyInput, SetupStep, VaultSpec } from '../../core/api/setup'
import { vaultFieldError, type VaultFailure } from '../../core/setup/flow'
import { BusyLabel, CopyCommand, Details, FailCard, Frame, Heading, Notice, Tries, type RailStep } from './parts'
import { progress } from './rail'
import { ReportButton } from './ReportButton'

type Choice = 'local' | 'yubikey' | 'user'

const CHOICES: { id: Choice; title: string; about: string }[] = [
  { id: 'local', title: 'Local key (recommended)', about: 'Seal makes a key file on this machine. Nothing to plug in.' },
  { id: 'yubikey', title: 'YubiKey', about: 'The key stays on your YubiKey. You touch it to unlock the vault.' },
  { id: 'user', title: 'My own age key', about: 'Use an encryption key you already manage yourself.' },
]

const WHERE = [
  'Local key: a file under ~/.seal/keys/ on this machine.',
  'Vault: ~/.seal/config/vault/vault.age, encrypted with age.',
  'Seal encrypts and decrypts a test value before it uses a new vault.',
]

/** The rail's line for a failed vault step. */
export const VAULT_FAILED: Record<VaultFailure['kind'], string> = {
  'needs-tool': 'Failed: encryption tool missing',
  'cannot-open': 'Failed: vault can’t be opened',
  'needs-terminal': 'Failed: needs a terminal',
  'no-answer': 'Failed: no YubiKey answered',
  'other': 'Needs attention',
  'unknown': 'Needs attention',
}

function Failure({ f, onCheckAgain }: { f: VaultFailure; onCheckAgain: () => void }) {
  const details = { summary: `1 request to this server, ${f.status ? `answered with HTTP ${f.status}` : 'no answer'}: ${f.message}`, lines: [`${f.request} → ${f.status ?? 'no answer'}`, f.message, ...(f.hint ? [f.hint] : [])] }
  const report = <ReportButton facts={{ step: 'vault', request: f.request, status: f.status, code: f.code, at: f.at }} />
  const again = <><button type="button" className="btn btn-primary" onClick={onCheckAgain}>Check again</button>{report}</>
  switch (f.kind) {
    case 'needs-tool':
      return (
        <FailCard title="The encryption tool is not installed on this machine" details={details} actions={again}>
          <div className="muted">Seal encrypts the vault with a small free program called <span className="code">age</span>. Seal could not find it, so nothing was created or changed.</div>
          <Tries>
            <li>Install it in a terminal, then press Check again: <span className="code">brew install age</span> on macOS, <span className="code">sudo apt install age</span> on Debian or Ubuntu.</li>
            <li>Already installed? Restart Seal from a terminal where <span className="code">age --version</span> works.</li>
          </Tries>
        </FailCard>
      )
    case 'cannot-open':
      return (
        <FailCard title="The key on this machine does not open the existing vault" details={details} actions={again}>
          <div className="muted">Seal found a vault file, but it was encrypted with a different key. Seal has not changed or removed anything.</div>
          <Tries>
            <li>Restore the key file that belongs to this vault, from a backup or the machine it came from. Then press Check again.</li>
            <li>Or move the old vault aside in a terminal and create a new one. API keys stored in the old vault are then not available to Seal; you add them again.</li>
          </Tries>
          <CopyCommand command="mv ~/.seal/config/vault/vault.age ~/.seal/config/vault/vault.age.bak" />
          <div className="hint">Seal does not delete a vault for you. The old file stays where you moved it.</div>
        </FailCard>
      )
    case 'needs-terminal':
      return (
        <FailCard title="This key has to be made in a terminal" details={details} actions={again}>
          <div className="muted">Your YubiKey needs a terminal to set up its key. Nothing was created yet.</div>
          <Tries><li>Run this in a terminal on the machine that runs Seal, then press Check again:</li></Tries>
          {f.hint ? <CopyCommand command={f.hint} /> : null}
        </FailCard>
      )
    case 'no-answer':
      return (
        <FailCard title="No YubiKey answered" details={details} actions={<><button type="button" className="btn btn-primary" onClick={onCheckAgain}>Try again</button>{report}</>}>
          <div className="muted">Seal asked for a YubiKey and none responded. No vault was created.</div>
          <Tries>
            <li>Plug the YubiKey into this machine, then press Try again.</li>
            <li>Touch the YubiKey when it blinks. It only waits a short time for the touch.</li>
            <li>No YubiKey at hand? Choose Local key above instead.</li>
          </Tries>
        </FailCard>
      )
    case 'unknown':
      return (
        <FailCard title="Seal did not answer in time" details={details} actions={again}>
          <div className="muted">The vault may or may not have been made. Check again to see what Seal has now.</div>
        </FailCard>
      )
    default:
      return (
        <FailCard title="The vault was not created" details={details} actions={again}>
          <div className="muted">{f.message}{f.hint ? `. ${f.hint}` : ''}</div>
        </FailCard>
      )
  }
}

/**
 * A vault Seal cannot use, with the two ways out of it: supply a key that opens
 * this vault file, or start over (the old file is moved aside, never deleted).
 * "Check again" is kept, but it is no longer the only action — it cannot change
 * a missing or mismatched key.
 */
function Recovery({ step, busy, failure, onUseKey, onStartOver, onReload }: {
  step: SetupStep
  busy: boolean
  failure: VaultFailure | null
  onUseKey: (input: RecoveryKeyInput) => void
  onStartOver: (spec: VaultSpec) => void
  onReload: () => void
}) {
  const [path, setPath] = useState('')
  const [text, setText] = useState('')
  const [confirming, setConfirming] = useState(false)
  const fieldError = busy ? null : vaultFieldError(failure)
  const canUse = !busy && (path.trim() !== '' || text.trim() !== '')
  const canStartOver = step.actions.includes('start-over')
  const title = step.code === 'key_no_match'
    ? 'The key and the vault do not match'
    : step.code === 'key_file_unreadable'
      ? 'The key this vault was made with cannot be found'
      : 'The vault needs attention'
  const use = () => onUseKey(text.trim() ? { identity_text: text.trim() } : { identity_path: path.trim() })
  return (
    <Notice title={title}>
      <div className="muted">{step.detail ?? 'Seal cannot use the vault yet.'}</div>
      <div className="field">
        <label htmlFor="vault-recovery-path">Key file</label>
        <input id="vault-recovery-path" className={`input${fieldError?.field === 'identity_path' ? ' is-bad' : ''}`}
          value={path} placeholder="/home/you/keys/seal.txt" disabled={busy}
          aria-invalid={fieldError?.field === 'identity_path' ? true : undefined}
          onChange={(e) => setPath(e.target.value)} />
        {fieldError?.field === 'identity_path'
          ? <span className="field-error">Seal refused this key: {fieldError.message}</span>
          : <span className="hint">The full path to the age identity file that belongs to this vault.</span>}
      </div>
      <div className="field">
        <label htmlFor="vault-recovery-text">Or paste its contents</label>
        <textarea id="vault-recovery-text" className={`input${fieldError?.field === 'identity_text' ? ' is-bad' : ''}`}
          rows={3} value={text} disabled={busy} placeholder="AGE-SECRET-KEY-…"
          aria-invalid={fieldError?.field === 'identity_text' ? true : undefined}
          onChange={(e) => setText(e.target.value)} />
        {fieldError?.field === 'identity_text'
          ? <span className="field-error">Seal refused this key: {fieldError.message}</span>
          : <span className="hint">Saved with owner-only permissions. Seal never shows it again.</span>}
      </div>
      <div className="row-12 wrap">
        <button type="button" className="btn btn-primary" disabled={!canUse} onClick={use}>
          <BusyLabel busy={busy} idle="Use this key" working="Testing the key…" />
        </button>
        {canStartOver
          ? <button type="button" className="btn" disabled={busy} onClick={() => setConfirming(true)}>Start this vault over</button>
          : null}
        <button type="button" className="btn" disabled={busy} onClick={onReload}>
          <BusyLabel busy={busy} idle="Check again" working="Checking…" />
        </button>
      </div>
      {confirming ? (
        <div className="card card-pad col" role="group" aria-label="Start this vault over">
          <span className="muted">This moves the current vault file beside itself, then makes a new vault with a new local key. Nothing is deleted, but the old vault cannot be read with the new key.</span>
          <div className="row-12">
            <button type="button" className="btn btn-primary" disabled={busy} onClick={() => onStartOver({ backend: 'local' })}>Start this vault over</button>
            <button type="button" className="btn" disabled={busy} onClick={() => setConfirming(false)}>Go back</button>
          </div>
        </div>
      ) : null}
    </Notice>
  )
}

export function VaultStep({ rail, step, busy, failure, onCreate, onReopen, onReload, onUseKey, onStartOver, onNext }: {
  rail: RailStep[]
  step: SetupStep | undefined
  busy: boolean
  failure: VaultFailure | null
  onCreate: (spec: VaultSpec) => void
  onReopen: () => void
  onReload: () => void
  onUseKey: (input: RecoveryKeyInput) => void
  onStartOver: (spec: VaultSpec) => void
  /** On from a vault that is already open: the provider step. */
  onNext?: () => void
}) {
  const [choice, setChoice] = useState<Choice>('local')
  const [recipient, setRecipient] = useState('')
  const [identity, setIdentity] = useState('')
  const [touch, setTouch] = useState(true)
  const [pin, setPin] = useState(true)
  const [last, setLast] = useState<'create' | 'reopen' | null>(null)
  const actions = step?.actions ?? []
  const spec = (): VaultSpec => choice === 'local' ? { backend: 'local' }
    : choice === 'yubikey' ? { backend: 'yubikey', touch, pin }
    : { backend: 'user', recipient: recipient.trim(), identity_path: identity.trim() }
  const create = (s: VaultSpec) => { setLast('create'); onCreate(s) }
  const reopen = () => { setLast('reopen'); onReopen() }
  const checkAgain = () => (failure?.kind === 'unknown' || last === null ? onReload() : last === 'reopen' ? reopen() : create(spec()))
  const ownKeyMissing = choice === 'user' && (!recipient.trim() || !identity.trim())
  // A refusal of one own-key field is shown next to that field instead of in the general card.
  const fieldError = choice === 'user' && !busy ? vaultFieldError(failure) : null
  // The recovery card owns the failure when the step offered it a recovery
  // action, so a refused key is marked under its field, not repeated in a card.
  const showingRecovery = step !== undefined && (actions.includes('use-key') || actions.includes('start-over'))
  const recoveryField = showingRecovery && !busy ? vaultFieldError(failure) : null
  return (
    <Frame subtitle="First-run setup" steps={rail} foot={<span className="hint push">Nothing leaves this machine in this step.</span>}>
      <Heading eyebrow="Step 2 of 4" progress={progress(2, failure !== null)} title="Create your vault">
        {failure?.kind === 'needs-tool' ? 'The vault is an encrypted file on this machine that holds your API keys. It has not been created yet.'
          : failure?.kind === 'cannot-open' ? 'The vault is an encrypted file on this machine that holds your API keys. One already exists here from an earlier setup.'
          : `The vault is an encrypted file on this machine that holds your API keys, so they are never written to config in cleartext.${actions.includes('create') ? ' Choose what unlocks it.' : ''}`}
      </Heading>
      <div className="onb-content">
        {failure?.kind === 'needs-tool' && !busy ? null : actions.includes('create') ? (
          <>
            <div className="col" role="radiogroup" aria-label="What unlocks the vault">
              {CHOICES.map((c) => (
                <label key={c.id} className={`option${choice === c.id ? ' is-selected' : ''}`}>
                  <input type="radio" name="vault-key" checked={choice === c.id} disabled={busy} onChange={() => setChoice(c.id)} />
                  <span className="t-label nowrap" style={{ width: 184, flexShrink: 0 }}>{c.title}</span>
                  <span className="muted grow">{c.about}</span>
                </label>
              ))}
            </div>
            {choice === 'yubikey' ? (
              <div className="field" role="group" aria-label="What the YubiKey asks for">
                <label className="check"><input type="checkbox" checked={touch} disabled={busy} onChange={(e) => setTouch(e.target.checked)} />Require a touch</label>
                <label className="check"><input type="checkbox" checked={pin} disabled={busy} onChange={(e) => setPin(e.target.checked)} />Require the PIN</label>
                <span className="hint">Asked each time Seal opens the vault. Without either, anyone with the YubiKey plugged in can open it.</span>
              </div>
            ) : null}
            {choice === 'user' ? (
              <>
                <p className="muted measure">Use this only if you already have an <span className="code">age</span> key; otherwise choose Local key and Seal makes one for you.
                  To make one in a terminal, run the command below. The recipient is the public <span className="code">age1…</span> key it prints; the identity file path is the full path of the file it wrote.</p>
                <CopyCommand command="mkdir -p ~/.config/age && age-keygen -o ~/.config/age/keys.txt" />
                <div className="field"><label htmlFor="vault-recipient">Recipient (public key)</label>
                  <input id="vault-recipient" className={`input${fieldError?.field === 'recipient' ? ' is-bad' : ''}`} value={recipient} placeholder="age1…" onChange={(e) => setRecipient(e.target.value)}
                    aria-invalid={fieldError?.field === 'recipient' ? true : undefined} aria-describedby={fieldError?.field === 'recipient' ? 'vault-recipient-error' : undefined} />
                  {fieldError?.field === 'recipient' ? <span className="field-error" id="vault-recipient-error">Seal refused this recipient: {fieldError.message}</span> : null}
                </div>
                <div className="field"><label htmlFor="vault-identity">Identity file path</label>
                  <input id="vault-identity" className={`input${fieldError?.field === 'identity_path' ? ' is-bad' : ''}`} value={identity} placeholder="/home/you/.config/age/keys.txt" onChange={(e) => setIdentity(e.target.value)}
                    aria-invalid={fieldError?.field === 'identity_path' ? true : undefined} aria-describedby={fieldError?.field === 'identity_path' ? 'vault-identity-error' : 'vault-identity-hint'} />
                  {fieldError?.field === 'identity_path'
                    ? <span className="field-error" id="vault-identity-error">Seal refused this path: {fieldError.message}</span>
                    : <span className="hint" id="vault-identity-hint">The full path to the key file that belongs to that recipient.</span>}
                </div>
              </>
            ) : null}
            <div className="row-16">
              <button type="button" className="btn btn-primary" disabled={busy || ownKeyMissing} onClick={() => create(spec())}>
                <BusyLabel busy={busy} idle="Create vault" working="Creating vault…" />
              </button>
              <span className="hint">Seal tests the new vault before using it.</span>
            </div>
          </>
        ) : step?.status === 'ready' ? (
          // A vault that is ready has nothing to do on this page, so without a
          // way on it would be a dead end: the provider page's Back leads here.
          <Notice title="The vault is open">
            <p>{step.detail ?? 'Seal can use the keys in it.'}</p>
            <div><button type="button" className="btn btn-primary" onClick={onNext}>Continue to providers</button></div>
          </Notice>
        ) : actions.includes('resume') ? (
          <Notice title="The vault was not finished">
            <p>A key is already recorded, but the vault file was not made yet.</p>
            <div><button type="button" className="btn" disabled={busy} onClick={() => create({ backend: 'resume' })}>
              <BusyLabel busy={busy} idle="Finish creating the vault" working="Finishing…" />
            </button></div>
          </Notice>
        ) : actions.includes('reopen') ? (
          <Notice title="The vault is not open">
            <p>{step?.detail ?? 'The vault exists, but Seal has not opened it.'}</p>
            <div><button type="button" className="btn" disabled={busy} onClick={reopen}>
              <BusyLabel busy={busy} idle="Reopen the vault" working="Opening…" />
            </button></div>
          </Notice>
        ) : step && (actions.includes('use-key') || actions.includes('start-over')) ? (
          <Recovery step={step} busy={busy} failure={failure} onUseKey={onUseKey}
            onStartOver={onStartOver} onReload={onReload} />
        ) : step ? (
          <Notice title="The vault needs attention">
            <p>{step.detail ?? 'Seal cannot use the vault yet.'}</p>
            <div><button type="button" className="btn" onClick={onReload}>Check again</button></div>
          </Notice>
        ) : null}
        {busy && last === 'create' ? (
          <div className="card card-pad col" aria-live="polite">
            <div className="row-12"><span className="spin" aria-hidden="true" /><span className="t-head">Generating a key and testing an encrypt and decrypt round-trip…</span></div>
            <div className="hint" style={{ marginLeft: 28 }}>{choice === 'yubikey' ? 'Touch your YubiKey if it blinks.' : 'Usually done in a second or two.'}</div>
          </div>
        ) : null}
        {failure && !busy && !fieldError && !recoveryField ? <Failure f={failure} onCheckAgain={checkAgain} /> : null}
        {failure ? null : <Details summary="Where the key and vault are stored, and the encryption tool" lines={WHERE} />}
      </div>
    </Frame>
  )
}
