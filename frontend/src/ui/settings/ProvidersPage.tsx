import { useState } from 'react'
import { shown, type Selection } from '../../core/settings/selection'
import { createProvidersPage, providerLabel, providerMeta, providerPill, splitProviders } from '../../core/settings/providers'
import { usePorts, useStore } from '../bind/core'
import { Plus } from './icons'
import { ItemRow } from './ItemRow'
import { NewProviderEditor } from './NewProviderEditor'
import { ProviderEditor } from './ProviderEditor'
import { StatePill } from './StatePill'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'
import { useFollowChanges } from './useFollowChanges'
import { useLeaveGuard } from './useLeaveGuard'

const GROUP = { padding: '16px 16px 4px' }

export function ProvidersPage() {
  const ports = usePorts()
  const [page] = useState(() => createProvidersPage(ports))
  useFollowChanges('providers', page.list)
  const state = useStore(page.list)
  const chosen = useStore(page.selection)
  const [typed, setTyped] = useState(false)
  const [newType, setNewType] = useState<string | undefined>(undefined)
  useLeaveGuard(typed)
  const { setUp, notSetUp } = splitProviders(state.data ?? [])
  const sel = shown(chosen, setUp.map((p) => p.name))
  const open = sel.kind === 'item' ? setUp.find((p) => p.name === sel.id) : undefined
  const choose = (s: Selection, type?: string) => {
    if (typed && !window.confirm('Leave without saving? What you typed is not kept.')) return
    setTyped(false)
    setNewType(type)
    page.selection.choose(s)
  }
  const startNew = (type?: string) => choose({ kind: 'new' }, type)
  const make = <button type="button" className="btn btn-sm push" onClick={() => startNew()}><Plus />Add provider</button>
  return (
    <>
      <ListColumn title="Providers" noun="Providers" state={{ phase: state.phase, hasData: state.data !== undefined }} count={setUp.length} action={make}>
        {sel.kind === 'new' ? <ItemRow title="New provider" meta="Fill in the form" active onOpen={() => undefined}><span className="unsaved push">Not created</span></ItemRow> : null}
        {setUp.length === 0 ? (
          <ListEmpty title="No provider set up yet" text="A provider runs the models your agents use, such as Anthropic, or Ollama on this machine." />
        ) : setUp.map((p) => {
          const pill = providerPill(p)
          return (
            <ItemRow key={p.name} title={providerLabel(p)} meta={providerMeta(p)} active={p === open} onOpen={() => choose({ kind: 'item', id: p.name })}>
              {p.isDefault ? <span className="pill pill-acc">Default</span> : null}
              {pill ? <StatePill {...pill} push /> : null}
            </ItemRow>
          )
        })}
        {notSetUp.length > 0 ? <span className="t-meta" style={GROUP}>Not set up yet</span> : null}
        {notSetUp.map((p) => (
          <ItemRow key={p.name} title={providerLabel(p)} meta={providerMeta(p)} active={false} onOpen={() => startNew(p.name)}>
            <span className="t-meta push">Set up</span>
          </ItemRow>
        ))}
      </ListColumn>
      {sel.kind === 'new' && state.data !== undefined
        ? <NewProviderEditor key={newType ?? ''} page={page} type={newType} onTyped={setTyped} onCancel={() => choose({ kind: 'none' })} />
        : open ? <ProviderEditor key={open.name} provider={open} page={page} onTyped={setTyped} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to edit yet. A new provider opens here." />
        : state.phase === 'failed' ? <EditorLoadFailed what="providers" error={state.error} onRetry={page.list.reload} />
        : <EditorLoading text="Loading providers…" />}
    </>
  )
}
