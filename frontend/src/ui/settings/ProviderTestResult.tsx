import type { ActionState } from '../../core/actions/runner'
import type { ProviderTest } from '../../core/api/providers'
import { testFailureSentence } from '../../core/settings/providers'
import { Check, Warn } from './icons'

const count = (n: number) => `${n} ${n === 1 ? 'model' : 'models'}`

/**
 * What a test found. It says what was checked, nothing more: "Connected" only
 * when the provider itself accepted the saved key; a provider with no key only
 * "answered".
 */
export function ProviderTestResult({ name, keyless, state, result }: { name: string; keyless: boolean; state: ActionState; result: ProviderTest | null }) {
  if (state.phase === 'pending') return <span className="result is-working"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Checking…</span>
  if (state.phase === 'done' && result?.ok && keyless && result.verified) {
    return <span className="result"><Check />{name} answered{result.models === null ? '' : ` · ${count(result.models)}`}</span>
  }
  if (state.phase === 'done' && result?.ok && !result.verified) {
    return (
      <span className="row-12">
        <span className="row warn"><Warn /><span>Saved, not checked</span></span>
        <span className="t-meta">Seal sent no request that needs the key, so the first session will show whether it is accepted.</span>
      </span>
    )
  }
  if (state.phase === 'done' && result?.ok) {
    const meta = [result.models === null ? '' : count(result.models), result.latencyMs === null ? '' : `${result.latencyMs} ms`].filter(Boolean).join(' · ')
    return (
      <span className="row-12">
        <span className="result"><Check />Connected</span>
        {meta ? <span className="t-meta nowrap">{meta}</span> : null}
      </span>
    )
  }
  const why = state.phase === 'done' ? testFailureSentence(result?.cause ?? null)
    : state.phase === 'idle' ? null : state.error.message
  if (why === null) return null
  return <span className="row warn"><Warn /><span>Test failed: {why}</span></span>
}
