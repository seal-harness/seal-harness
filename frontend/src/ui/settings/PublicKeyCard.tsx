import { useState } from 'react'
import type { Repo } from '../../core/api/repos'
import { deployKeysPage, type RepoCheckState } from '../../core/settings/repos'
import { copyText } from '../platform/clipboard'
import { Check, Warn } from './icons'
import { RepoCheckResult } from './RepoCheckResult'

/**
 * The deploy key's public half, to add on GitHub. The private half never
 * leaves the machine that runs Seal. With `onTest`, it offers Test access,
 * which can only pass once the key is added on GitHub.
 */
export function PublicKeyCard({ repo, check, blocked = null, onTest }: { repo: Repo; check?: RepoCheckState; blocked?: string | null; onTest?: () => void }) {
  const [copied, setCopied] = useState<boolean | null>(null)
  const page = deployKeysPage(repo)
  if (!repo.publicKey) {
    return <p className="t-meta">Seal has no public key for this repository, so there is nothing to add on GitHub from here.</p>
  }
  return (
    <div className="card card-pad col-12" style={{ maxWidth: 640 }}>
      <div className="col-4">
        <span className="t-label">Public key for this repository</span>
        <span className="hint">Add it on GitHub as a deploy key. Allow write access only if agents need to push. The private half stays on the machine that runs Seal.</span>
      </div>
      <span className="mono clip" aria-label="Public key">{repo.publicKey}</span>
      <div className="row-12">
        <button type="button" className="btn btn-sm" onClick={() => void copyText(repo.publicKey ?? '').then(setCopied)}>Copy public key</button>
        <span role="status">
          {copied === true ? <span className="result"><Check />Copied</span>
            : copied === false ? <span className="row warn"><Warn />The browser did not allow copying. Select the key and copy it by hand.</span> : null}
        </span>
        {page ? <a href={page} target="_blank" rel="noreferrer" className="push" style={{ display: 'inline-flex', alignItems: 'center', minHeight: 24 }}>Open GitHub deploy-key settings</a> : null}
      </div>
      {onTest ? (
        <div className="col-4">
          <div className="row-12">
            <button type="button" className="btn btn-sm" disabled={blocked !== null || check?.phase === 'checking'} aria-describedby="pkCheckHint" onClick={onTest}>Test access</button>
            <span role="status"><RepoCheckResult repo={repo} state={check} /></span>
          </div>
          <span className="hint" id="pkCheckHint">{blocked ?? 'After adding the key on GitHub, press Test access.'}</span>
        </div>
      ) : null}
    </div>
  )
}
