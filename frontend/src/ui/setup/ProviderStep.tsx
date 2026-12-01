import { useState } from 'react'
import type { ApiError } from '../../core/api/client'
import type { ProviderCard } from '../../core/api/setup'
import { providerBlocked } from '../../core/setup/flow'
import { CheckIcon, Frame, Heading, Notice, WarnIcon, type RailStep } from './parts'
import { providerAbout, providerName, readinessPill } from './providers'
import { progress } from './rail'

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
        <button type="button" className="btn btn-sm" onClick={onCheckAgain}>Check again</button>
        {card.id === 'ollama' ? <button type="button" className="btn btn-sm" onClick={onOtherAddress}>Use Ollama on another machine</button> : null}
        {skipping ? null : <button type="button" className="btn btn-sm btn-quiet" onClick={() => setSkipping(true)}>Continue without a working provider</button>}
      </div>
      {skipping ? (
        <div className="col-4" role="group" aria-label="Continue without a working provider">
          <span className="muted">Open Seal now? Messages fail until {providerName(card)} is available or another provider is set up in Settings › Providers.</span>
          <div className="row-12">
            <button type="button" className="btn btn-sm" onClick={onSkip}>Open Seal</button>
            <button type="button" className="btn btn-sm btn-quiet" onClick={() => setSkipping(false)}>Go back</button>
          </div>
          {skipFailure ? <span className="bad" role="alert">Seal could not make {providerName(card)} the default, so setup is not finished: {skipFailure.message}</span> : null}
        </div>
      ) : null}
    </Notice>
  )
}

export function ProviderStep({ rail, providers, selected, loading, skipFailure, onSelect, onContinue, onCheckAgain, onOtherAddress, onSkip }: {
  rail: RailStep[]
  providers: ProviderCard[]
  selected: string | null
  loading: boolean
  /** Why going on without a working provider failed, if it did. */
  skipFailure: ApiError | null
  onSelect: (id: string) => void
  onContinue: () => void
  onCheckAgain: () => void
  /** Go on to connect anyway, to give the provider another address. */
  onOtherAddress: () => void
  /** Finish setup without a working provider; the chosen one becomes the default. */
  onSkip: () => void
}) {
  const card = providers.find((c) => c.id === selected)
  const blocked = providerBlocked(card)
  return (
    <Frame
      subtitle="First-run setup"
      steps={rail}
      foot={
        <>
          <button type="button" className="btn btn-primary" disabled={!card || blocked} onClick={onContinue}>
            {card ? `Continue with ${providerName(card)}` : 'Continue'}
          </button>
          <span className="hint push">{blocked ? 'Start Ollama, use one on another machine, or pick another provider.' : 'Nothing is sent yet.'}</span>
        </>
      }
    >
      <Heading eyebrow="Step 3 of 4" progress={progress(3)} title="Choose a provider">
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
      </div>
    </Frame>
  )
}
