import type { Channel } from '../../core/api/channels'
import { Cross, Warn } from '../settings/icons'

/** Shown only when the channel's credential is missing or can't be read. Live connection status is not known here. */
export function ChannelPill({ channel, push }: { channel: Channel; push?: boolean }) {
  const at = push ? ' push' : ''
  if (channel.authStatus === 'vault-locked') return <span className={`pill pill-bad${at}`}><Cross size={10} />Vault locked</span>
  if (channel.authStatus === 'missing-credential') {
    return <span className={`pill pill-warn${at}`}><Warn />{channel.kind === 'telegram' ? 'No token' : 'No account number'}</span>
  }
  return null
}
