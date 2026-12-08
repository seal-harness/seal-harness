import { useState } from 'react'
import type { ApiError } from '../../core/api/client'
import type { ProviderCard } from '../../core/api/setup'
import { needsKey, providerBlocked, vaultClosed, type ConnectInput, type ConnectState } from '../../core/setup/flow'
import { BusyLabel, CheckIcon, Details, Frame, Heading, Notice, WarnIcon, type RailStep } from './parts'
import { providerAbout, providerName, readinessPill } from './providers'
import { progress } from './rail'
import { ConnectResult, testOutcome } from './ConnectResult'

const NAME_OK = /^[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?$/
/** Providers whose address may be changed although they don't need one: a remote Ollama, an Anthropic proxy. */
const OPTIONAL_ADDRESS: Record<string, string> = { ollama: 'http://localhost:11434', anthropic: 'https://api.anthropic.com' }
const RESERVED = ['all', 'default', 'anthropic', 'ollama', 'ollama-cloud', 'openrouter', 'openai', 'openai-compatible']

/**
 * Step 3: choose a provider and connect it.
 *
 * Choosing and connecting are one task, so they are one page. The page holds the
 * key, name and address as local state, and **is remounted whenever the chosen
 * provider changes** (the caller keys it by the provider's id). That remount is
 * what stops a key typed for one provider being submitted under another: the
 * old page's state, including the key, dies with it.
 */
export function ProviderStep({ rail, providers, selected, loading, skipFailure, state, vaultReady, onSelect, onConnect, onTest, onFinish, onBack, onReopen, onToVault, onChooseModel, onCheckAgain, onOtherAddress, onSkip }: {
  rail: RailStep[]
  providers: ProviderCard[]
  selected: string | null
  loading: boolean
  /** Why going on without a working provider failed, if it did. */
  skipFailure: ApiError | null
  /** How the last save-and-test is going, or how it ended. */
  state: ConnectState
  /** The vault the Back button leads to has a control to offer. */
  vaultReady: boolean
  onSelect: (id: string) => void
  onConnect: (input: ConnectInput) => void
  onTest: () => void
  onFinish: () => void
  /** Back to the vault: the step before this one. */
  onBack: () => void
  onReopen: () => void
  onToVault: () => void
  onChooseModel?: (model: string) => Promise<boolean>
  onCheckAgain: () => void
  /** Use a provider that isn't reachable yet, by giving it another address. */
  onOtherAddress: () => void
  /** Finish setup without a working provider; the chosen one becomes the default. */
  onSkip: () => void
}) {
  const card = providers.find((c) => c.id === selected)
  const blocked = providerBlocked(card)
  const [apiKey, setApiKey] = useState('')
  const [name, setName] = useState('')
  const [address, setAddress] = useState('')
  const [sentAddress, setSentAddress] = useState('')
  const optionalAddress = card && !card.requires_base_url ? OPTIONAL_ADDRESS[card.id] : undefined
  /** The address Seal uses now when the field is left empty. */
  const configuredAddress = card?.base_url ?? null
  const label = card ? providerName(card) : ''
  // Read once: saving the key makes the provider configured, and the field must stay for a new key.
  const [keyed] = useState(() => (card ? needsKey(card) : false))
  const working = state.phase === 'saving' || state.phase === 'testing'
  const saved = 'saved' in state && state.saved
  const nameOk = !card?.requires_name || (NAME_OK.test(name.trim()) && !name.includes('--') && !RESERVED.includes(name.trim()))
  const addressOk = card?.requires_base_url ? /^https?:\/\/\S+$/.test(address.trim()) : address.trim() === '' || /^https?:\/\/\S+$/.test(address.trim())
  const outcome = testOutcome(state)
  const closed = vaultClosed(state)
  const rejected = outcome === 'key-rejected'
  const throttled = outcome === 'rate-limited'
  const failed = (state.phase === 'test-failed' && !throttled) || state.phase === 'failed'
  const ready = (!keyed || apiKey.trim() !== '' || (saved && !rejected)) && nameOk && addressOk
  const submit = () => {
    onConnect({ apiKey: apiKey.trim() || undefined, name, baseUrl: address })
    setApiKey('')
    setSentAddress(address.trim())
  }

  const primary = !card
    // Nothing chosen yet: one disabled primary, and a hint saying what to do.
    ? <button type="button" className="btn btn-primary" disabled>Save and test</button>
    : state.phase === 'connected'
      ? <button type="button" className="btn btn-primary" onClick={onFinish}>Finish setup</button>
      : throttled
        ? <button type="button" className="btn btn-primary" onClick={onFinish}>Finish setup (key not tested)</button>
        : closed === 'locked'
          ? <button type="button" className="btn btn-primary" onClick={onReopen}>Reopen the vault</button>
          : closed === 'missing'
            ? <button type="button" className="btn btn-primary" onClick={onToVault}>Go back to step 2</button>
            : failed && saved && apiKey.trim() === '' && !rejected && address.trim() === sentAddress
              ? <button type="button" className="btn btn-primary" onClick={onTest}>{outcome === 'unreachable' ? 'Try again' : 'Test again'}</button>
              : <button type="button" className="btn btn-primary" disabled={working || !ready || blocked} onClick={submit}>
                  <BusyLabel busy={working} idle={failed ? 'Save and test again' : keyed ? 'Save and test' : `Use ${label} and test`} working="Testing…" />
                </button>

  return (
    <Frame
      subtitle="First-run setup"
      steps={rail}
      foot={
        <>
          {primary}
          {/* Back is only offered where it leads somewhere: a vault step with
              a control on it. A ready vault's page offers "Continue to
              providers", so the control is never inert. */}
          {vaultReady ? <button type="button" className="btn" disabled={working} onClick={onBack}>Back</button> : null}
          {!card
            ? <span className="hint push">Pick a provider to start.</span>
            : blocked
            ? <span className="hint push">Start Ollama, use one on another machine, or pick another provider.</span>
            : throttled
            ? <span className="hint push">If the key is wrong, sessions fail until you replace it.</span>
            : closed
            ? <span className="hint push">Reopening changes nothing in the vault. Keys already in it stay as they are.</span>
            : failed && saved
            ? <button type="button" className="btn push" onClick={onFinish}>{outcome === 'unreachable' ? 'Continue anyway (the key stays untested)' : 'Continue anyway (sessions fail until this is fixed)'}</button>
            : <span className="hint push">The test only lists models. Your key is never shown again after saving.</span>}
        </>
      }
    >
      <Heading eyebrow="Step 3 of 4" progress={progress(3, failed)} title="Choose a provider">
        Which service should run the model? Pick one to start. You can add more later.
      </Heading>
      <div className="onb-content">
        {providers.length === 0 ? <p className="muted">Seal offered no providers. Check that the server is up to date.</p> : null}
        <div className="col" role="radiogroup" aria-label="Model provider">
          {providers.map((c) => {
            const pill = readinessPill(c.readiness, c.readiness_models)
            const on = c.id === selected
            return (
              <label key={c.id} className={`option${on ? ' is-selected' : ''}`}>
                <input type="radio" name="provider" checked={on} onChange={() => onSelect(c.id)} />
                <span className="t-label nowrap" style={{ width: 148, flexShrink: 0 }}>{providerName(c)}</span>
                <span className="muted grow">{providerAbout(c)}</span>
                {c.model && !c.requires_name ? <span className="code nowrap" title="Model for new sessions">{c.model}</span> : null}
                {c.isDefault ? <span className="pill pill-acc">Current</span> : null}
                {pill ? <span className={`pill pill-${pill.tone}`}>{pill.tone === 'ok' ? <CheckIcon /> : <WarnIcon />}{pill.text}</span> : null}
              </label>
            )
          })}
        </div>
        {card && blocked ? <DownNotice key={card.id} card={card} skipFailure={skipFailure} onCheckAgain={onCheckAgain} onOtherAddress={onOtherAddress} onSkip={onSkip} /> : null}
        {loading ? <span className="hint" aria-live="polite">Checking…</span> : null}
        {card ? (
          <>
            {card.requires_name ? (
              <div className="field"><label htmlFor="connect-name">Name</label>
                <input id="connect-name" className={`input${nameOk || !name ? '' : ' is-bad'}`} value={name} disabled={working || saved} placeholder="local-vllm" onChange={(e) => setName(e.target.value)} />
                <span className="hint">1–32 characters: a–z, 0–9 and “-”. It names this provider in Seal.</span>
              </div>
            ) : null}
            {card.requires_base_url ? (
              <div className="field"><label htmlFor="connect-address">Address</label>
                <input id="connect-address" className="input" value={address} disabled={working || saved} placeholder="https://llm.example.dev/v1" onChange={(e) => setAddress(e.target.value)} />
              </div>
            ) : null}
            {optionalAddress !== undefined ? (
              <div className="field"><label htmlFor="connect-address">Address (optional)</label>
                <input id="connect-address" className={`input mono${addressOk ? '' : ' is-bad'}`} value={address} disabled={working} placeholder={configuredAddress ?? optionalAddress} spellCheck={false}
                  aria-invalid={addressOk ? undefined : true} onChange={(e) => setAddress(e.target.value)} aria-describedby="connect-address-hint" />
                <span className="hint" id="connect-address-hint">{addressOk
                  ? configuredAddress !== null ? `Empty: keeps ${configuredAddress}. Type another address to use ${card.id === 'ollama' ? 'Ollama' : label} somewhere else.`
                  : card.id === 'ollama' ? `Empty: Ollama on this machine (${optionalAddress}). Type an address to use Ollama running on another machine.` : `Empty: ${label}'s own address. Type one only to go through a proxy or gateway.`
                  : 'Start with http:// or https://.'}</span>
              </div>
            ) : null}
            {keyed ? (
              <div className="field"><label htmlFor="connect-key">API key</label>
                <div className="row-12">
                  <input id="connect-key" type="password" autoComplete="off" className={`input grow${saved && state.phase === 'connected' ? ' is-ok' : rejected && apiKey === '' ? ' is-bad' : ''}`} value={apiKey} disabled={working}
                    aria-invalid={rejected && apiKey === '' ? true : undefined} aria-describedby={rejected ? 'connect-key-error' : undefined}
                    placeholder={saved ? 'A key is saved. It isn’t shown again; paste a new one to replace it.' : undefined}
                    onChange={(e) => setApiKey(e.target.value)} />
                  {saved && !rejected ? <span className="result nowrap"><CheckIcon size={14} />Saved to vault</span> : null}
                </div>
                {rejected ? <span className="field-error" id="connect-key-error">{label} did not accept this key. Paste it again here.</span>
                  : closed ? <span className="hint">Cleared. Paste the key again once the vault is open.</span>
                  : saved ? null : <span className="hint">It is hidden as you type.</span>}
              </div>
            ) : null}
            <ConnectResult label={label} card={card} state={state} name={card.requires_name ? name.trim() : card.id} onToVault={onToVault} onTestAgain={onTest} onChooseModel={onChooseModel} />
            {state.phase === 'idle' ? <Details summary="What the test will send. Nothing is sent until you press the button." lines={[
              ...(keyed || !card.configured || address.trim() ? ['POST /api/providers: save the provider (and key or address) to this server'] : []),
              'PUT /api/providers/default: use it for new sessions',
              `POST /api/providers/${card.id}/test: ask ${label} for its model list; no tokens are spent`,
            ]} /> : null}
          </>
        ) : null}
      </div>
    </Frame>
  )
}

/** Why Ollama can't be used right now, and the three ways past it. */
function DownNotice({ card, skipFailure, onCheckAgain, onOtherAddress, onSkip }: { card: ProviderCard; skipFailure: ApiError | null; onCheckAgain: () => void; onOtherAddress: () => void; onSkip: () => void }) {
  const [skipping, setSkipping] = useState(false)
  const text = card.readiness === 'not-installed'
    ? <>Ollama is not installed on this machine. Install it from ollama.com, start it with <span className="code">ollama serve</span>, then check again.</>
    : card.readiness === 'no-models'
      ? <>Ollama is running but has no models yet. Download one with <span className="code">ollama pull</span> and a model name, then check again.</>
      : <>Ollama is probably not started. Start it in a terminal with <span className="code">ollama serve</span> and then check again.</>
  return (
    <Notice title={card.readiness === 'no-models' ? 'Ollama has no models yet' : 'Seal cannot reach Ollama on this machine'} live>
      <div className="muted">{text}</div>
      <div className="row-12">
        <button type="button" className="btn" onClick={onCheckAgain}>Check again</button>
        {card.id === 'ollama' ? <button type="button" className="btn" onClick={onOtherAddress}>Use Ollama on another machine</button> : null}
        {skipping ? null : <button type="button" className="btn" onClick={() => setSkipping(true)}>Continue without a working provider</button>}
      </div>
      {skipping ? (
        <div className="col-4" role="group" aria-label="Continue without a working provider">
          <span className="muted">Open Seal now? Messages fail until {providerName(card)} is available or another provider is set up in Settings › Providers.</span>
          <div className="row-12">
            <button type="button" className="btn" onClick={onSkip}>Open Seal</button>
            <button type="button" className="btn" onClick={() => setSkipping(false)}>Go back</button>
          </div>
          {skipFailure ? <span className="bad" role="alert">Seal could not make {providerName(card)} the default, so setup is not finished: {skipFailure.message}</span> : null}
        </div>
      ) : null}
    </Notice>
  )
}
