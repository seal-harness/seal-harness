import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Channel } from '../../core/api/channels'
import { channelTitle, type ChannelsPage } from '../../core/automation/channels'
import { usePorts, useStore } from '../bind/core'
import { ConfirmDialog } from '../settings/ConfirmDialog'
import { Cross } from '../settings/icons'
import { BackToList } from '../settings/steps'
import { ActionFailed } from './ActionFailed'
import { ChannelPill } from './ChannelPill'

const CARD = { maxWidth: 640 }

/**
 * In place of the form while the vault is locked: Seal can't read the
 * stored token, so a form here could only be saved blind. The channel can
 * still be removed from Seal's settings.
 */
export function ChannelLocked({ channel, page, onRetry }: { channel: Channel; page: ChannelsPage; onRetry: () => void }) {
  const ports = usePorts()
  const [at, setAt] = useState(0)
  const [asking, setAsking] = useState(false)
  const [remove] = useState(() => createAction(async () => {
    const r = await page.remove(channel.id)
    setAt(ports.clock.now())
    setAsking(false)
    return r
  }))
  const removing = useStore(remove)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">{channelTitle(channel)}</h2>
        <ChannelPill channel={channel} />
      </div>
      <div className="editor-body">
        <div className="fail" role="alert" style={CARD}>
          <div className="fail-head">
            <span className="mark mark-bad" role="img" aria-label="Failed"><Cross size={10} /></span>
            <span className="t-head">Seal cannot read the channel's token</span>
          </div>
          <div className="fail-body">
            <p>The vault is locked, so Seal can't read this channel's stored token. A channel that is already running may keep working. Signal doesn't use the vault.</p>
            <p className="t-label" style={{ marginTop: 8 }}>What to try</p>
            <ol>
              <li>Unlock the vault on the machine Seal runs on, then try again.</li>
              <li>If it does not unlock, tell whoever runs this server what this card says.</li>
            </ol>
          </div>
          <div className="fail-actions">
            <button type="button" className="btn btn-sm btn-primary" onClick={onRetry}>Try again</button>
          </div>
        </div>
        <p className="muted" style={{ maxWidth: 600 }}>The channel's settings are unchanged. The form comes back once the vault is unlocked.</p>
      </div>
      <ActionFailed state={removing} at={at} title="The channel was not removed" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {removing.phase === 'unknown' ? <span className="warn">No answer from Seal. The channel is still listed, so it was probably not removed.</span> : null}
        </div>
        <button type="button" className="btn btn-danger push" onClick={() => setAsking(true)}>Remove channel</button>
      </div>
      {asking ? (
        <ConfirmDialog title={<>Remove {channelTitle(channel)}?</>} confirm="Remove channel" busy={removing.phase === 'pending'}
          onConfirm={() => void remove.start(undefined)} onCancel={() => setAsking(false)}>
          <p className="muted">This removes the channel from Seal's settings. This cannot be undone.</p>
          {channel.kind === 'telegram' ? <p className="muted">The vault is locked, so its stored token can't be deleted now and stays in the vault.</p> : null}
          <p className="muted">If the channel is running, it keeps running until Seal restarts.</p>
        </ConfirmDialog>
      ) : null}
    </div>
  )
}
