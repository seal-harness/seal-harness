import type { ProviderCard } from '../../core/api/setup'
import { providerBlocked } from '../../core/setup/flow'
import { CheckIcon, Frame, Heading, Notice, WarnIcon, type RailStep } from './parts'
import { providerAbout, providerName, readinessPill } from './providers'
import { progress } from './rail'

function DownNotice({ card, onCheckAgain }: { card: ProviderCard; onCheckAgain: () => void }) {
  const text = card.readiness === 'not-installed'
    ? <>Ollama is not installed on this machine. Install it from ollama.com, start it with <span className="code">ollama serve</span>, then check again.</>
    : card.readiness === 'no-models'
      ? <>Ollama is running but has no models yet. Download one with <span className="code">ollama pull</span> and a model name, then check again.</>
      : <>Ollama is probably not started. Start it in a terminal with <span className="code">ollama serve</span> and then check again.</>
  return (
    <Notice title={card.readiness === 'no-models' ? 'Ollama has no models yet' : 'Seal cannot reach Ollama on this machine'} live>
      <div className="muted">{text}</div>
      <div><button type="button" className="btn btn-sm" onClick={onCheckAgain}>Check again</button></div>
    </Notice>
  )
}

export function ProviderStep({ rail, providers, selected, loading, onSelect, onContinue, onCheckAgain }: {
  rail: RailStep[]
  providers: ProviderCard[]
  selected: string | null
  loading: boolean
  onSelect: (id: string) => void
  onContinue: () => void
  onCheckAgain: () => void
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
          <span className="hint push">{blocked ? 'Start Ollama, or pick another provider.' : 'Nothing is sent yet.'}</span>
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
                {c.isDefault ? <span className="pill pill-acc">Current</span> : null}
                {pill ? <span className={`pill pill-${pill.tone}`}>{pill.tone === 'ok' ? <CheckIcon /> : <WarnIcon />}{pill.text}</span> : null}
              </label>
            )
          })}
        </div>
        {card && blocked ? <DownNotice card={card} onCheckAgain={onCheckAgain} /> : null}
        {loading ? <span className="hint" aria-live="polite">Checking…</span> : null}
      </div>
    </Frame>
  )
}
