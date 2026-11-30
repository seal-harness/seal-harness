import { useState } from 'react'
import type { ProviderCard, SetupState } from '../../core/api/setup'
import type { ConnectState } from '../../core/setup/flow'
import { stepOf } from '../../core/setup/flow'
import { BusyLabel, CheckIcon, Frame, Heading, WarnIcon, type RailStep } from './parts'
import { providerName } from './providers'

type Row = { name: string; text: string; ok: boolean }

const plain = (s: string | null | undefined) => (s ?? '').replace(/`/g, '')

function rows(data: SetupState, isProtected: boolean, card: ProviderCard | undefined, connect: ConnectState): Row[] {
  const vault = stepOf(data, 'vault')
  const provider = stepOf(data, 'provider')
  const tested = connect.phase === 'connected'
  // Only a model chosen for the provider is named. The server's provider line names the model it falls
  // back to, which the provider may not have, so it is never shown as ready.
  const model = card?.default_model ?? null
  const list: Row[] = [
    { name: 'Access', ok: isProtected, text: isProtected ? 'Passkey registered for this address' : 'Not protected: anyone who can reach this address can use Seal' },
    { name: 'Vault', ok: vault?.status === 'ready', text: vault?.status === 'ready' ? `Open. ${plain(vault.detail)}` : plain(vault?.detail) || 'Not ready' },
    {
      name: 'Provider',
      ok: provider?.status === 'ready' && tested,
      text: !card ? plain(provider?.detail) || 'Not chosen'
        : tested ? `${providerName(card)} passed the test${connect.models !== null ? ` and listed ${connect.models} ${connect.models === 1 ? 'model' : 'models'}` : ''}`
        : `${providerName(card)} is saved, not tested`,
    },
  ]
  if (!card) return list
  return [...list, model
    ? { name: 'Model', ok: true, text: `${model} is used for new sessions` }
    : { name: 'Model', ok: false, text: 'None chosen. Choose the model for new sessions in Settings, Providers.' }]
}

export function DoneStep({ rail, data, isProtected, card, connect, onSend, onOpen }: {
  rail: RailStep[]
  data: SetupState
  isProtected: boolean
  card: ProviderCard | undefined
  connect: ConnectState
  onSend: (text: string) => Promise<string | null>
  onOpen: () => void
}) {
  const [text, setText] = useState('Say hello and list the tools you can use.')
  const [sending, setSending] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const list = rows(data, isProtected, card, connect)
  const allOk = data.required_complete && list.every((r) => r.ok)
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
        </>
      }
    >
      <Heading eyebrow={allOk ? 'All four steps passed' : 'Setup finished'} eyebrowTone={allOk ? 'ok' : undefined} progress={['on', 'on', 'on', 'on']} title="Seal Harness is ready">
        This is what Seal reports right now.
      </Heading>
      <div className="onb-content">
        <ul className="card" aria-label="Setup check" style={{ listStyle: 'none', margin: 0, padding: 0 }}>
          {list.map((r) => (
            <li key={r.name} className="card-row">
              <span className={`mark ${r.ok ? 'mark-ok' : 'mark-warn'}`} role="img" aria-label={r.ok ? 'Passed' : 'Needs attention'}>{r.ok ? <CheckIcon /> : <WarnIcon />}</span>
              <span className="strong" style={{ width: 84, flexShrink: 0 }}>{r.name}</span>
              <span className="muted grow">{r.text}</span>
              <span className={`pill ${r.ok ? 'pill-ok' : 'pill-warn'}`}>{r.ok ? 'Ready' : 'Check'}</span>
            </li>
          ))}
        </ul>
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
