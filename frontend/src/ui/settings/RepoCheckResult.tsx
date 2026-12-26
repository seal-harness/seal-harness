import { isVaultLocked } from '../../core/api/client'
import type { Repo } from '../../core/api/repos'
import { checkFailureSentence, checkPassDetail, type RepoCheckState } from '../../core/settings/repos'
import { Check, Warn } from './icons'

/**
 * What the last access check found. It says only what was checked: that
 * Seal, on the machine it runs on, can read the repository with the saved
 * sign-in. Nothing the host said is shown.
 */
export function RepoCheckResult({ repo, state }: { repo: Repo; state: RepoCheckState | undefined }) {
  if (!state) return null
  if (state.phase === 'checking') return <span className="result is-working"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Checking access…</span>
  if (state.phase === 'failed') {
    const why = isVaultLocked(state.error) ? 'the vault is locked, so Seal could not use the saved sign-in.' : state.error.message
    return <span className="row warn"><Warn /><span>Not checked: {why}</span></span>
  }
  const r = state.result
  if (r.ok) {
    return (
      <span className="row-12">
        <span className="result"><Check />Seal can read this repository</span>
        <span className="t-meta nowrap">{checkPassDetail(r)}</span>
      </span>
    )
  }
  return <span className="row warn"><Warn /><span>Seal could not read this repository: {checkFailureSentence(r.cause, repo)}</span></span>
}

