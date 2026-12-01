import { useState } from 'react'
import { createAccessPage, idPrefix, sortPasskeys } from '../../core/settings/access'
import { shown, type Selection } from '../../core/settings/selection'
import { usePorts, useStore } from '../bind/core'
import { browserPasskeys } from '../platform/passkeyDevice'
import { AddPasskey } from './AddPasskey'
import { Plus } from './icons'
import { ItemRow } from './ItemRow'
import { AccessPill, PasskeyEditor, shortDate, SwitchOffHelp } from './PasskeyEditor'
import { StatePill } from './StatePill'
import { EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'
import { useLeaveGuard } from './useLeaveGuard'
import { BackToList } from './steps'
import { useFollowChanges } from './useFollowChanges'

export function AccessPage() {
  const ports = usePorts()
  const [page] = useState(() => createAccessPage(ports, browserPasskeys))
  useFollowChanges('access', page.list)
  const state = useStore(page.list)
  const chosen = useStore(page.selection)
  const status = useStore(page.status)
  const [typed, setTyped] = useState(false)
  useLeaveGuard(typed)
  const keys = sortPasskeys(state.data ?? [])
  const sel = shown(chosen, keys.map((k) => k.id))
  const open = sel.kind === 'item' ? keys.find((k) => k.id === sel.id) : undefined
  const choose = (s: Selection) => {
    if (typed && !window.confirm('Leave without saving? The name you typed is not kept.')) return
    setTyped(false)
    page.selection.choose(s)
  }
  const startNew = () => choose({ kind: 'new' })
  const make = <button type="button" className="btn btn-sm push" onClick={startNew}><Plus />Add a passkey</button>
  return (
    <>
      <ListColumn title="Passkeys" noun="Passkeys" state={{ phase: state.phase, hasData: state.data !== undefined }} count={keys.length} action={make}>
        {sel.kind === 'new' ? <ItemRow title="New passkey" meta="Not added yet" active onOpen={startNew} /> : null}
        {keys.length === 0 ? (
          <ListEmpty title="No passkeys" text="A passkey lets you sign in to this page with your device's screen lock or a security key. Without one, anyone who can reach the address has full control." />
        ) : keys.map((k) => (
          <ItemRow key={k.id} title={k.label} meta={`${idPrefix(k.id)} · registered for ${k.rpId} · added ${shortDate(k.createdAt)}`} active={k === open} onOpen={() => choose({ kind: 'item', id: k.id })}>
            {k.current ? <StatePill text="Works here" tone="ok" push /> : <StatePill text="Other address" tone="warn" push />}
          </ItemRow>
        ))}
      </ListColumn>
      {sel.kind === 'new' && state.data !== undefined ? <AddPasskey page={page} onDone={() => choose({ kind: 'none' })} />
        : open ? <PasskeyEditor key={open.id} passkey={open} all={keys} page={page} onTyped={setTyped} />
        : state.data !== undefined ? (
          <div className="editor">
            <div className="page-head"><BackToList /><h2 className="t-head">Access</h2><AccessPill status={status} /></div>
            <div className="editor-body"><SwitchOffHelp status={status} /></div>
          </div>
        )
        : state.phase === 'failed' ? <EditorLoadFailed what="passkeys" error={state.error} onRetry={page.list.reload} />
        : <EditorLoading text="Loading passkeys…" />}
    </>
  )
}
