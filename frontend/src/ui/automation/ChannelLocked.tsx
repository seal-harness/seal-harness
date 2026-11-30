import type { Channel } from '../../core/api/channels'
import { channelTitle } from '../../core/automation/channels'
import { Cross } from '../settings/icons'
import { BackToList } from '../settings/steps'
import { ChannelPill } from './ChannelPill'

const CARD = { maxWidth: 640 }

/**
 * In place of the form while the vault is locked: Seal can't read the
 * stored token, so a form here could only be saved blind.
 */
export function ChannelLocked({ channel, onRetry }: { channel: Channel; onRetry: () => void }) {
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
    </div>
  )
}
