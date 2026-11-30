import type { ProviderCard } from '../../core/api/setup'
import type { ConnectState } from '../../core/setup/flow'
import { CheckIcon, Details, FailCard, Tries } from './parts'

const STAGE = {
  save: 'The provider was not saved',
  default: 'The provider was saved but not made the default',
  test: 'The test could not run',
} as const

/** Progress, success or failure of saving and testing the provider. */
export function ConnectResult({ label, card, state }: { label: string; card: ProviderCard; state: ConnectState }) {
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
      return (
        <div className="okcard" role="status" aria-live="polite">
          <div className="okcard-head">
            <span className="mark mark-ok"><CheckIcon /></span>
            <span className="t-head">Connected to {label}</span>
            <span className="muted push">{state.models !== null ? `${state.models} ${state.models === 1 ? 'model' : 'models'} listed · ` : ''}no tokens spent</span>
          </div>
          {card.default_model ? (
            <div className="card-row"><span className="faint">Default model</span><span className="code">{card.default_model}</span><span className="muted">used for new sessions</span></div>
          ) : null}
          <Details inCard summary="The test read the model list with the saved settings." lines={[
            `POST /api/providers/${card.id}/test → passed${state.models !== null ? `, ${state.models} models` : ''}`,
          ]} />
        </div>
      )
    case 'test-failed':
      return (
        <FailCard title={`${label} did not pass the test`} meta="Setup is not finished yet"
          details={{ summary: `The test answered: ${state.message}`, lines: [`POST /api/providers/${card.id}/test → did not pass`, state.message] }}>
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
          details={{ summary: state.error.status ? `The request was answered with HTTP ${state.error.status}` : 'The request got no answer', lines: [state.error.message, ...(state.error.hint ? [state.error.hint] : [])] }}>
          <div>{state.error.kind === 'unknown' ? 'Seal did not answer in time; the step may or may not have happened.' : state.error.message}</div>
          {state.error.hint ? <div className="muted">{state.error.hint}</div> : null}
        </FailCard>
      )
    default:
      return null
  }
}
