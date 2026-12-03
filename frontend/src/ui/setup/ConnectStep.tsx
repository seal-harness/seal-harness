import { useState } from 'react'
import type { ProviderCard } from '../../core/api/setup'
import { needsKey, vaultClosed, type ConnectInput, type ConnectState } from '../../core/setup/flow'
import { BusyLabel, CheckIcon, Details, Frame, Heading, type RailStep } from './parts'
import { providerName } from './providers'
import { progress } from './rail'
import { ConnectResult, testOutcome } from './ConnectResult'

const NAME_OK = /^[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?$/
/** Providers whose address may be changed although they don't need one: a remote Ollama, an Anthropic proxy. */
const OPTIONAL_ADDRESS: Record<string, string> = { ollama: 'http://localhost:11434', anthropic: 'https://api.anthropic.com' }
const RESERVED = ['all', 'default', 'anthropic', 'ollama', 'ollama-cloud', 'openrouter', 'openai', 'openai-compatible']

export function ConnectStep({ rail, card, state, onConnect, onTest, onBack, onFinish, onReopen, onToVault, onChooseModel }: {
  rail: RailStep[]
  card: ProviderCard
  state: ConnectState
  onConnect: (input: ConnectInput) => void
  onTest: () => void
  onBack: () => void
  onFinish: () => void
  onReopen: () => void
  onToVault: () => void
  onChooseModel?: (model: string) => Promise<boolean>
}) {
  const [apiKey, setApiKey] = useState('')
  const [name, setName] = useState('')
  const [address, setAddress] = useState('')
  const [sentAddress, setSentAddress] = useState('')
  const optionalAddress = card.requires_base_url ? undefined : OPTIONAL_ADDRESS[card.id]
  /** The address Seal uses now when the field is left empty. */
  const configuredAddress = card.base_url ?? null
  const label = providerName(card)
  // Read once: saving the key makes the provider configured, and the field must stay for a new key.
  const [keyed] = useState(() => needsKey(card))
  const working = state.phase === 'saving' || state.phase === 'testing'
  const saved = 'saved' in state && state.saved
  const nameOk = !card.requires_name || (NAME_OK.test(name.trim()) && !name.includes('--') && !RESERVED.includes(name.trim()))
  const addressOk = card.requires_base_url ? /^https?:\/\/\S+$/.test(address.trim()) : address.trim() === '' || /^https?:\/\/\S+$/.test(address.trim())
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
  const primary = state.phase === 'connected'
    ? <button type="button" className="btn btn-primary" onClick={onFinish}>Finish setup</button>
    : throttled
      ? <button type="button" className="btn btn-primary" onClick={onFinish}>Finish setup (key not tested)</button>
    : closed === 'locked'
      ? <button type="button" className="btn btn-primary" onClick={onReopen}>Reopen the vault</button>
    : closed === 'missing'
      ? <button type="button" className="btn btn-primary" onClick={onToVault}>Go back to step 2</button>
    : failed && saved && apiKey.trim() === '' && !rejected && address.trim() === sentAddress
      ? <button type="button" className="btn btn-primary" onClick={onTest}>{outcome === 'unreachable' ? 'Try again' : 'Test again'}</button>
      : <button type="button" className="btn btn-primary" disabled={working || !ready} onClick={submit}>
          <BusyLabel busy={working} idle={failed ? 'Save and test again' : keyed ? 'Save and test' : `Use ${label} and test`} working="Testing…" />
        </button>
  return (
    <Frame
      subtitle="First-run setup"
      steps={rail}
      foot={
        <>
          {primary}
          <button type="button" className="btn" disabled={working} onClick={onBack}>Back</button>
          {throttled
            ? <span className="hint push">If the key is wrong, sessions fail until you replace it.</span>
            : closed
            ? <span className="hint push">Reopening changes nothing in the vault. Keys already in it stay as they are.</span>
            : failed && saved
            ? <button type="button" className="btn btn-quiet push" onClick={onFinish}>{outcome === 'unreachable' ? 'Continue anyway (the key stays untested)' : 'Continue anyway (sessions fail until this is fixed)'}</button>
            : <span className="hint push">The test only lists models. Your key is never shown again after saving.</span>}
        </>
      }
    >
      <Heading eyebrow="Step 4 of 4" progress={progress(4, failed)} title={`Connect ${label}`}>
        {keyed
          ? `Paste your ${label} API key. Seal saves it to the vault, then asks for your model list to check the key works.`
          : `Seal makes ${label} the provider for new sessions, then asks it for its model list to check it works.`}
      </Heading>
      <div className="onb-content">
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
      </div>
    </Frame>
  )
}
