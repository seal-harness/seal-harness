import { useEffect, useState } from 'react'
import { chatAddress, tabChar } from '../../core/harness/tabs'
import type { OpenTab } from '../../core/wire/session'
import { usePorts } from '../bind/core'
import { copyText } from '../platform/clipboard'

const howTo = (address: string) => `From Telegram or Signal: ${address} <message>`

/** The tab's character in a list row; its tooltip says how a chat message reaches it. */
export function TabBadge({ tab }: { tab: OpenTab | undefined }) {
  const c = tab ? tabChar(tab.index) : null
  if (!tab || c === null) return null
  return <span className="srow-tab mono" role="img" aria-label={`Tab ${c}`} title={`Tab ${c}. ${howTo(`/${c}`)}`}>{c}</span>
}

/**
 * How to write to this tab from a chat channel: `/3 <message>`, with a button
 * that copies the `/3 ` to start such a message with.
 */
export function ChatAddress({ tab }: { tab: OpenTab | undefined }) {
  const ports = usePorts()
  const [copied, setCopied] = useState<boolean | null>(null)
  useEffect(() => (copied === null ? undefined : ports.clock.setTimer(2000, () => setCopied(null))), [copied, ports])
  const address = tab ? chatAddress(tab) : null
  if (address === null) return null
  return (
    <span className="chat-address t-meta nowrap" title={`Messages starting with ${address} go to this tab`}>
      From Telegram or Signal: <span className="mono">{address} &lt;message&gt;</span>
      <button type="button" className="btn btn-xs" aria-label={`Copy ${address}`} onClick={() => void copyText(`${address} `).then(setCopied)}>
        {copied === true ? 'Copied' : copied === false ? "Couldn't copy" : 'Copy'}
      </button>
    </span>
  )
}
