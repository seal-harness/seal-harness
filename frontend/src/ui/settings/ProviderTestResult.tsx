import type { ActionState } from '../../core/actions/runner'
import type { ProviderTest } from '../../core/api/providers'
import { testFailureSentence } from '../../core/settings/providers'
import { Check, Warn } from './icons'

/** What a test of the saved key found. It says what was checked, nothing more. */
export function ProviderTestResult({ state, result }: { state: ActionState; result: ProviderTest | null }) {
  if (state.phase === 'pending') return <span className="result is-working"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Testing the saved key…</span>
  if (state.phase === 'done' && result?.ok && !result.verified) {
    // The provider answered without needing the key, so nothing says the key works.
    return (
      <span className="row-12">
        <span className="row warn"><Warn /><span>Saved, not checked</span></span>
        <span className="t-meta">Seal could not check the key with the provider. The first session will show whether it works.</span>
      </span>
    )
  }
  if (state.phase === 'done' && result?.ok) {
    return (
      <span className="row-12">
        <span className="result"><Check />Connected</span>
        <span className="t-meta nowrap">The saved key works{result.models === null ? '' : ` · ${result.models} models`}</span>
      </span>
    )
  }
  const why = state.phase === 'done' ? testFailureSentence(result?.cause ?? null)
    : state.phase === 'idle' ? null : state.error.message
  if (why === null) return null
  return <span className="row warn"><Warn /><span>Test failed: {why}</span></span>
}
