import { useState } from 'react'
import type { ProviderCard } from '../../core/api/setup'
import { needsKey, type ConnectInput, type ConnectState } from '../../core/setup/flow'
import { BusyLabel, CheckIcon, Details, Frame, Heading, type RailStep } from './parts'
import { providerName } from './providers'
import { progress } from './rail'
import { ConnectResult } from './ConnectResult'

const NAME_OK = /^[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?$/
const RESERVED = ['all', 'default', 'anthropic', 'ollama', 'ollama-cloud', 'openrouter', 'openai', 'openai-compatible']

export function ConnectStep({ rail, card, state, onConnect, onTest, onBack, onFinish }: {
  rail: RailStep[]
  card: ProviderCard
  state: ConnectState
  onConnect: (input: ConnectInput) => void
  onTest: () => void
  onBack: () => void
  onFinish: () => void
}) {
  const [apiKey, setApiKey] = useState('')
  const [name, setName] = useState('')
  const [address, setAddress] = useState('')
  const label = providerName(card)
  const keyed = needsKey(card)
  const working = state.phase === 'saving' || state.phase === 'testing'
  const saved = 'saved' in state && state.saved
  const nameOk = !card.requires_name || (NAME_OK.test(name.trim()) && !name.includes('--') && !RESERVED.includes(name.trim()))
  const addressOk = !card.requires_base_url || /^https?:\/\/\S+$/.test(address.trim())
  const ready = (!keyed || apiKey.trim() !== '' || saved) && nameOk && addressOk
  const failed = state.phase === 'test-failed' || state.phase === 'failed'
  const submit = () => {
    onConnect({ apiKey: apiKey.trim() || undefined, name, baseUrl: address })
    setApiKey('')
  }
  const primary = state.phase === 'connected'
    ? <button type="button" className="btn btn-primary" onClick={onFinish}>Finish setup</button>
    : failed && saved && apiKey.trim() === ''
      ? <button type="button" className="btn btn-primary" onClick={onTest}>Test again</button>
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
          {failed && saved
            ? <button type="button" className="btn btn-quiet push" onClick={onFinish}>Continue anyway (sessions fail until this is fixed)</button>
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
        {keyed ? (
          <div className="field"><label htmlFor="connect-key">API key</label>
            <div className="row-12">
              <input id="connect-key" type="password" autoComplete="off" className={`input grow${saved && state.phase === 'connected' ? ' is-ok' : ''}`} value={apiKey} disabled={working}
                placeholder={saved ? 'A key is saved. It isn’t shown again; paste a new one to replace it.' : undefined}
                onChange={(e) => setApiKey(e.target.value)} />
              {saved ? <span className="result nowrap"><CheckIcon size={14} />Saved to vault</span> : null}
            </div>
            {saved ? null : <span className="hint">It is hidden as you type.</span>}
          </div>
        ) : null}
        <ConnectResult label={label} card={card} state={state} />
        {state.phase === 'idle' ? <Details summary="What the test will send. Nothing is sent until you press the button." lines={[
          ...(keyed || !card.configured ? ['POST /api/providers: save the provider (and key) to this server'] : []),
          'PUT /api/providers/default: use it for new sessions',
          `POST /api/providers/${card.id}/test: ask ${label} for its model list; no tokens are spent`,
        ]} /> : null}
      </div>
    </Frame>
  )
}
