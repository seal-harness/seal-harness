import type { Channel } from '../../core/api/channels'
import { channelTitle } from '../../core/automation/channels'
import { ChannelPill } from './ChannelPill'

/** One channel. Its token is never shown. */
export function ChannelEditor({ channel }: { channel: Channel }) {
  const telegram = channel.kind === 'telegram'
  return (
    <div className="editor">
      <div className="page-head">
        <h2 className="t-head">{channelTitle(channel)}</h2>
        <ChannelPill channel={channel} />
        <span className="t-meta">People on the list can start and drive sessions from {telegram ? 'Telegram' : 'Signal'}</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="row-16">
            <div className="field grow"><label htmlFor="chLabel">Label</label><input id="chLabel" className="input" type="text" value={channel.label ?? ''} readOnly /></div>
            <div className="field" style={{ width: 200 }}><label htmlFor="chLimit">Message length limit</label><input id="chLimit" className="input" type="text" value={channel.textChunkLimit ?? 'Default'} readOnly /></div>
          </div>
          {telegram ? null : <div className="field"><label htmlFor="chAccount">Signal account</label><input id="chAccount" className="input mono" type="text" value={channel.account ?? ''} readOnly /></div>}
          <div className="field">
            <span className="field-label" id="chWho">Who may write</span>
            <div className="card" role="list" aria-labelledby="chWho">
              {channel.allowFrom === null ? <div className="card-row" role="listitem"><span className="strong">Anyone</span></div>
                : channel.allowFrom.length === 0 ? <div className="card-row" role="listitem"><span className="muted">Nobody may write.</span></div>
                : channel.allowFrom.map((p) => <div key={p} className="card-row" role="listitem" style={{ padding: '8px 16px' }}><span className="mono">{p}</span></div>)}
            </div>
          </div>
        </div>
      </div>
    </div>
  )
}
