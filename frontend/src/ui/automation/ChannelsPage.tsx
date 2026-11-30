import { useState } from 'react'
import { channelTitle, createChannelsPage, whoMayWrite } from '../../core/automation/channels'
import { shown, type Selection } from '../../core/settings/selection'
import { usePorts, useStore } from '../bind/core'
import { ItemRow } from '../settings/ItemRow'
import { EditorEmpty, EditorLoadFailed, EditorLoading, ListColumn, ListEmpty } from '../settings/states'
import { useLeaveGuard } from '../settings/useLeaveGuard'
import { ChannelEditor } from './ChannelEditor'
import { ChannelLocked } from './ChannelLocked'
import { ChannelPill } from './ChannelPill'

export function ChannelsPage() {
  const ports = usePorts()
  const [page] = useState(() => createChannelsPage(ports))
  const state = useStore(page.list)
  const chosen = useStore(page.selection)
  const drafts = useStore(page.drafts)
  const [typed, setTyped] = useState(false)
  useLeaveGuard(typed || Object.keys(drafts.items).length > 0)
  const channels = state.data ?? []
  const sel = shown(chosen, channels.map((c) => c.id))
  const choose = (s: Selection) => {
    if (typed && !window.confirm('Leave without saving? The token you typed is not kept.')) return
    setTyped(false)
    page.selection.choose(s)
  }
  const open = sel.kind === 'item' ? channels.find((c) => c.id === sel.id) : undefined
  return (
    <>
      <ListColumn title="Channels" noun="Channels" state={{ phase: state.phase, hasData: state.data !== undefined }} count={channels.length}>
        {channels.length === 0 ? (
          <ListEmpty title="No channels yet" text="A channel lets the people you list start and drive sessions from Telegram or Signal." />
        ) : channels.map((c) => (
          <ItemRow key={c.id} title={channelTitle(c)} meta={whoMayWrite(c.allowFrom)} active={c === open} onOpen={() => choose({ kind: 'item', id: c.id })}>
            <ChannelPill channel={c} push />
            {drafts.items[c.id] ? <span className="unsaved">Unsaved</span> : null}
          </ItemRow>
        ))}
      </ListColumn>
      {open && open.authStatus === 'vault-locked' ? <ChannelLocked key={open.id} channel={open} onRetry={() => void page.list.reload()} />
        : open ? <ChannelEditor key={open.id} channel={open} page={page} onTyped={setTyped} />
        : state.data !== undefined ? <EditorEmpty text="Nothing to show yet. A new channel opens here." />
        : state.phase === 'failed' ? <EditorLoadFailed what="channels" error={state.error} onRetry={page.list.reload} />
        : <EditorLoading text="Loading channels…" />}
    </>
  )
}
