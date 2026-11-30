import type { Drafts } from '../../core/drafts/drafts'
import { useStore } from '../bind/core'

/** The message box. It owns only its draft, so typing redraws nothing else. */
export function Composer({ sessionId, drafts, label }: { sessionId: string; drafts: Drafts; label: string }) {
  const draft = useStore(drafts.draft(sessionId))
  return (
    <div className="composer">
      <textarea
        rows={1}
        aria-label={`Message to ${label}`}
        placeholder={`Message ${label}…`}
        value={draft.text}
        onChange={(e) => drafts.set(sessionId, e.target.value)}
      />
      {!draft.saved && (
        <div className="composer-bar">
          <span className="t-meta warn" role="status">This draft can't be kept if the page reloads.</span>
        </div>
      )}
    </div>
  )
}
