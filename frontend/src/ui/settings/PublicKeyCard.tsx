import { useState } from 'react'
import type { Repo } from '../../core/api/repos'
import { deployKeysPage } from '../../core/settings/repos'
import { copyText } from '../platform/clipboard'
import { Check, Warn } from './icons'

/** The deploy key's public half, to add on GitHub. The private half never leaves the machine that runs Seal. */
export function PublicKeyCard({ repo }: { repo: Repo }) {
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
    </div>
  )
}
