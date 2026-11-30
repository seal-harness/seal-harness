import { useState } from 'react'
import { createSecretsPage } from '../../core/settings/secrets'
import { shown, type Selection } from '../../core/settings/selection'
import { usePorts, useStore } from '../bind/core'
import { ItemRow } from './ItemRow'
import { SecretEditor } from './SecretEditor'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'
import { useLeaveGuard } from './useLeaveGuard'

export function SecretsPage() {
  const ports = usePorts()
  const [page] = useState(() => createSecretsPage(ports))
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
  return (
    <>
      <ListColumn title="Secrets" noun="Secrets" state={{ phase: state.phase, hasData: state.data !== undefined }} count={secrets.length}>
        {secrets.length === 0 ? (
          <ListEmpty title="No secrets yet" text="A secret is a value such as an API key or token, kept encrypted in the vault. Providers, repositories and channels refer to it by name." />
        ) : secrets.map((s) => (
          <ItemRow key={s.name} title={s.name} mono active={sel.kind === 'item' && sel.id === s.name} onOpen={() => choose({ kind: 'item', id: s.name })} />
        ))}
      </ListColumn>
      {sel.kind === 'item' ? <SecretEditor key={sel.id} name={sel.id} page={page} onTyped={setTyped} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to edit yet. A new secret opens here." />
        : state.phase === 'failed' ? <EditorLoadFailed what="secrets" error={state.error} onRetry={page.list.reload} />
        : <EditorLoading text="Loading secrets…" />}
    </>
  )
}
