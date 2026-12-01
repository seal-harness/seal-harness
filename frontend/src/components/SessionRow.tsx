import type { SessionInfo, SessionStatus } from '../types'
import type { SessionActivityState } from '../types/stream'
import { sessionDisplayTitle, shortenModel, providerFromRuntime, sessionStatusLabel } from '../types'
import { formatAge } from '../lib/tabStatus'
import { renderConfigurableLine, deriveRepoName, type TabLineData } from './ActiveTabs'
import type { TabLineField } from '../lib/tabLineConfig'
import { ROW_SESSION_NAME_INDENT_PX, ROW_SECOND_LINE_INDENT_PX } from './RowLayout'
import { ActivityDot } from './StatusDot'
import { StatusMenu } from './StatusMenu'

export function SessionRow({
  session,
  selected,
  onSelect,
  status,
  onSetStatus,
  activity,
  fields,
}: {
  session: SessionInfo
  selected: boolean
  onSelect: () => void
  /** The row's parking status, or undefined when unknown (older server). */
  status?: SessionStatus
  /** Present on every row that can be parked — i.e. all of them. */
  onSetStatus?: (status: SessionStatus) => void
  activity?: SessionActivityState
  /** Ordered list of fields to render on the second line — same config as
   *  Active Tabs / Running Harnesses tab rows. */
  fields?: TabLineField[]
}) {
  const isThinking = activity?.harness === 'thinking'
  const unread = activity?.unread ?? 0

  const rowClasses = [
    'agent-row session-row px-3 py-2',
    selected ? 'selected' : '',
    isThinking ? 'shimmer' : '',
  ].filter(Boolean).join(' ')

  const displayName = sessionDisplayTitle(session)
  const ageBasis = activity?.lastEntryAt ?? session.lastActive
  const age = formatAge(ageBasis) || 'now'

  return (
    <div className={rowClasses} onClick={onSelect}>
      <div className="flex items-center gap-2">
        {/* No leading slots on a session row: the name itself is inset to
            where a tab row's number starts (see RowLayout). The thinking dot
            sits immediately after the name rather than before it — there is
            no room before, since the name begins only 4px in from the row
            edge. The two are grouped so the dot stays attached to the name
            instead of being pushed to the row's trailing edge. */}
        <span className="flex items-center gap-1 mr-auto min-w-0">
          <span
            className="text-sm truncate"
            style={{
              color: 'var(--text-muted)',
              letterSpacing: 'var(--tracking-tight)',
              marginLeft: ROW_SESSION_NAME_INDENT_PX,
            }}
          >
            {displayName}
          </span>
          {isThinking && <ActivityDot activity="thinking" />}
        </span>
        {unread > 0 && (
          <span
            className="pill"
            style={{
              background: 'var(--accent-primary)',
              color: 'var(--text-primary)',
              padding: '0 0.4em',
              fontSize: '0.7em',
            }}
            aria-label={`${unread} new entries`}
          >
            {unread}
          </span>
        )}
        {/* The status pill (only when the status is not plain `recent`, which
            is the Recent list's own default) and the status control. The
            control REPLACED the separate Archive / Unarchive buttons: both of
            those were duplicates once `archived` and `recent` became menu
            items, and keeping them would re-create the "two ways to do it,
            one of them a surprise" problem the ✕ replacement exists to fix. */}
        {status && status !== 'recent' && (
          <span className="pill" data-testid={`session-status-pill-${session.id}`}>
            {sessionStatusLabel[status]}
          </span>
        )}
        {onSetStatus && (
          <StatusMenu
            current={status}
            onSetStatus={onSetStatus}
            label={displayName}
            testId={`session-status-${session.id}`}
          />
        )}
        <span className="pill token-count">{age}</span>
      </div>
      {(() => {
        const data: TabLineData = {
          provider: providerFromRuntime(session.runtime),
          model: session.model ? shortenModel(session.model) : '',
          repoName: deriveRepoName(session.repoUrl, session.agent),
          repoUrl: session.repoUrl,
          channel: session.channel,
          agent: session.agent,
          machine: session.machine,
        }
        const line = renderConfigurableLine(fields ?? [], data)
        if (!line) return null
        return (
          <div
            className="text-xs mt-0.5 flex items-center gap-1"
            style={{
              color: 'var(--text-muted)',
              lineHeight: 'var(--leading-tight)',
              marginLeft: ROW_SECOND_LINE_INDENT_PX,
            }}
            data-testid={`session-status-label-${session.id}`}
          >
            {line}
          </div>
        )
      })()}
    </div>
  )
}

