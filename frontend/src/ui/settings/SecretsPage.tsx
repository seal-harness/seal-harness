import { useState } from 'react'
import { isVaultLocked } from '../../core/api/client'
import { createSecretsPage } from '../../core/settings/secrets'
import { shown, type Selection } from '../../core/settings/selection'
import { usePorts, useStore } from '../bind/core'
import { Plus } from './icons'
import { ItemRow } from './ItemRow'
import { NewSecretEditor } from './NewSecretEditor'
import { SecretEditor } from './SecretEditor'
import { VaultLocked } from './VaultLocked'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'
import { BackHead } from './steps'
import { useLeaveGuard } from './useLeaveGuard'
import { useFollowChanges } from './useFollowChanges'

export function SecretsPage() {
  const ports = usePorts()
  const [page] = useState(() => createSecretsPage(ports))
  useFollowChanges('secrets', page.list)
  const state = useStore(page.list)
  const chosen = useStore(page.selection)
  const [typed, setTyped] = useState(false)
  useLeaveGuard(typed)
  const secrets = state.data ?? []
  const sel = shown(chosen, secrets.map((s) => s.name))
  const choose = (s: Selection) => {
    if (typed && !window.confirm('Leave without saving? The value you typed is not kept.')) return
    setTyped(false)
    page.selection.choose(s)
  }
  const startNew = () => choose({ kind: 'new' })
  const locked = state.phase === 'failed' && isVaultLocked(state.error)
  const lockedNote = (
    <div className="col" style={{ padding: 16 }}>
      <span className="t-label">Not shown: the vault is locked</span>
      <span className="muted">Your secrets are still stored. Their names appear here again once the vault is reopened.</span>
      <span className="t-meta">Secrets cannot be added while it is locked.</span>
    </div>
  )
  const make = <button type="button" className="btn btn-sm push" onClick={startNew}><Plus />Add secret</button>
  return (
    <>
      <ListColumn title="Secrets" noun="Secrets" state={{ phase: state.phase, hasData: state.data !== undefined }} count={secrets.length} action={make} failed={locked ? lockedNote : undefined}>
        {sel.kind === 'new' ? <ItemRow title="New secret" meta="Fill in the form" active onOpen={startNew}><span className="unsaved push">Not saved</span></ItemRow> : null}
        {secrets.length === 0 ? (
          <ListEmpty title="No secrets yet" text="A secret is a value such as an API key or token, kept encrypted in the vault. Providers, repositories and channels refer to it by name.">
            {sel.kind === 'new' ? null : <button type="button" className="btn btn-primary" onClick={startNew}><Plus />Add a secret</button>}
          </ListEmpty>
        ) : secrets.map((s) => (
          <ItemRow key={s.name} title={s.name} mono active={sel.kind === 'item' && sel.id === s.name} onOpen={() => choose({ kind: 'item', id: s.name })} />
        ))}
      </ListColumn>
      {sel.kind === 'new' && state.data !== undefined ? <NewSecretEditor page={page} onTyped={setTyped} onCancel={() => choose({ kind: 'none' })} />
        : sel.kind === 'item' ? <SecretEditor key={sel.id} name={sel.id} page={page} onTyped={setTyped} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to edit yet. A new secret opens here." />
        : locked ? <div className="editor"><BackHead /><div className="editor-body"><VaultLocked what="secret names can't be listed, added or changed" onReopen={page.reopenVault} /></div></div>
        : state.phase === 'failed' ? <EditorLoadFailed what="secrets" error={state.error} onRetry={page.list.reload} />
        : <EditorLoading text="Loading secrets…" />}
    </>
  )
}
