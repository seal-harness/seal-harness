import { useState } from 'react'
import { checkPill, createReposPage, SIGN_IN, splitAddress } from '../../core/settings/repos'
import { shown, type Selection } from '../../core/settings/selection'
import type { Repo } from '../../core/api/repos'
import { usePorts, useStore } from '../bind/core'
import { Plus } from './icons'
import { ItemRow } from './ItemRow'
import { NewRepositoryEditor } from './NewRepositoryEditor'
import { RepositoryEditor } from './RepositoryEditor'
import { StatePill } from './StatePill'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from './states'
import { useFollowChanges } from './useFollowChanges'
import { useLeaveGuard } from './useLeaveGuard'

function where(r: Repo): string {
  const a = splitAddress(r.url)
  return a ? `${a.host}/${a.owner}/${a.name}` : r.url
}

export function RepositoriesPage() {
  const ports = usePorts()
  const [page] = useState(() => createReposPage(ports))
  useFollowChanges('repos', page.list)
  const state = useStore(page.list)
  const chosen = useStore(page.selection)
  const checks = useStore(page.checks)
  const [typed, setTyped] = useState(false)
  useLeaveGuard(typed)
  const repos = state.data ?? []
  const sel = shown(chosen, repos.map((r) => r.id))
  const open = sel.kind === 'item' ? repos.find((r) => r.id === sel.id) : undefined
  const choose = (s: Selection) => {
    if (typed && !window.confirm('Leave without saving? What you typed is not kept.')) return
    setTyped(false)
    page.selection.choose(s)
  }
  const startNew = () => choose({ kind: 'new' })
  const make = <button type="button" className="btn btn-sm push" onClick={startNew}><Plus />Add repository</button>
  return (
    <>
      <ListColumn title="Repositories" noun="Repositories" state={{ phase: state.phase, hasData: state.data !== undefined }} count={repos.length} action={make}>
        {sel.kind === 'new' ? <ItemRow title="New repository" meta="Fill in the form" active onOpen={startNew}><span className="unsaved push">Not added</span></ItemRow> : null}
        {repos.length === 0 ? (
          <ListEmpty title="No repositories yet" text="A repository is a GitHub project that agents can clone and work in. Seal signs in to it with a key or token kept in the vault.">
            {sel.kind === 'new' ? null : <button type="button" className="btn btn-primary" onClick={startNew}><Plus />Add a repository</button>}
          </ListEmpty>
        ) : repos.map((r) => {
          const pill = checkPill(checks[r.id])
          return (
            <ItemRow key={r.id} title={r.id} meta={where(r)} active={r === open} onOpen={() => choose({ kind: 'item', id: r.id })}>
              <span className="pill push">{SIGN_IN[r.signIn].label}</span>
              {pill ? <StatePill {...pill} /> : null}
            </ItemRow>
          )
        })}
      </ListColumn>
      {sel.kind === 'new' && state.data !== undefined ? <NewRepositoryEditor page={page} onTyped={setTyped} onCancel={() => choose({ kind: 'none' })} />
        : open ? <RepositoryEditor key={open.id} repo={open} page={page} onTyped={setTyped} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to edit yet. A new repository opens here." />
        : state.phase === 'failed' ? <EditorLoadFailed what="repositories" error={state.error} onRetry={page.list.reload} />
        : <EditorLoading text="Loading repositories…" />}
    </>
  )
}
