import { Fragment, type ReactNode } from 'react'
import { useState } from 'react'
import type { TabInfo, TabStatus } from '../types'
import { tabIndexToChar, repoNameFromUrl } from '../types'
import type { SessionActivityState } from '../types/stream'
import { deriveTabStatusKind, type TabStatusKind } from '../lib/tabStatus'
import { StatusMenu } from './StatusMenu'
import type { SessionStatus } from '../types'
import type { TabLineField } from '../lib/tabLineConfig'
import { ActivityDot } from './StatusDot'
import { RowIndexSlot, RowStatusSlot, ROW_SECOND_LINE_INDENT_PX } from './RowLayout'
import ollamaIcon from '../../assets/ollama-icon.svg'
import openrouterIcon from '../../assets/openrouter-icon.svg'

// ── Tab second-line field rendering ───────────────────────────────────
// Each field type maps to a small render function that produces JSX (or
// null when the field has no data). The parent TabRow iterates over the
// configured field list and joins non-null results with "·" separators.

/** The default field order: provider + repo + channel (the backend,
 *  provenance, and origin signals). Model/agent are opt-in via the config
 *  popover. */
const DEFAULT_FIELDS: TabLineField[] = ['provider', 'repo', 'channel']

export interface TabLineData {
  provider: string
  model: string
  repoName: string
  repoUrl: string | null
  channel: string | null
  agent: string | null
  machine: string | null
}

/** Derive the repo display name from the repo URL, with a fallback to the
 *  agent name's "<repo>--<id>" prefix pattern for legacy sessions whose
 *  session.json predates the smRepoUrl field. Shared by TabRow and
 *  SessionRow so both sections agree on repo name derivation. */
export function deriveRepoName(repoUrl: string | null, agent: string | null): string {
  if (repoUrl) return repoNameFromUrl(repoUrl)
  if (agent && agent.includes('--')) return agent.split('--')[0] ?? ''
  return ''
}

/** Render a single field as a React node, or null when the field has no
 *  data to display. */
function renderTabLineField(field: TabLineField, data: TabLineData): ReactNode {
  switch (field) {
    case 'provider':
      return data.provider ? <ProviderBadge provider={data.provider} /> : null
    case 'model':
      return data.model ? (
        <span style={{ color: 'var(--text-faint)' }}>{data.model}</span>
      ) : null
    case 'repo':
      return data.repoName ? (
        <span
          className="truncate"
          style={{ color: 'var(--text-muted)' }}
          title={data.repoUrl ?? undefined}
        >
          {data.repoName}
        </span>
      ) : null
    case 'channel':
      return data.channel ? (
        <span style={{ color: 'var(--text-faint)' }}>{data.channel}</span>
      ) : null
    case 'agent':
      return data.agent ? (
        <span style={{ color: 'var(--text-faint)' }}>{data.agent}</span>
      ) : null
    case 'machine':
      return data.machine ? (
        <span style={{ color: 'var(--text-faint)' }}>{data.machine}</span>
      ) : null
  }
}

/** Render the configurable second line for a live tab. Iterates over the
 *  field list, renders each field that has data, and joins them with "·"
 *  separators. Returns null when no field has data. */
export function renderConfigurableLine(fields: TabLineField[], data: TabLineData): ReactNode {
  const ordered = fields.length > 0 ? fields : DEFAULT_FIELDS
  const parts: { key: string; node: ReactNode }[] = []
  for (let i = 0; i < ordered.length; i++) {
    const node = renderTabLineField(ordered[i]!, data)
    if (node) parts.push({ key: `field-${i}`, node })
  }
  if (parts.length === 0) return null
  return parts.flatMap(({ key, node }, i) =>
    i === 0 ? [
      <Fragment key={key}>{node}</Fragment>,
    ] : [
      <span key={`sep-${i}`} style={{ color: 'var(--text-faint)' }}>·</span>,
      <Fragment key={key}>{node}</Fragment>,
    ],
  )
}

// ── Provider badge ────────────────────────────────────────────────────
// A small provider icon shown next to a tab/session. Providers with a
// bundled logo render that logo; the rest fall back to a single-letter
// glyph on a colored chip. For OpenAI-compatible providers not in the static
// map, the icon is fetched from the provider's root page (see
// 'resolveProviderIcon').

interface ProviderBadgeSpec {
  title: string
  /** Bundled logo (imported SVG URL). Takes precedence over `char`. */
  icon?: string
  /** Glyph rendered when there is no `icon`. */
  char?: string
  /** Chip background. White for the black Ollama mark so it stays visible
   *  on the dark theme; transparent for the lime OpenRouter mark. */
  bg: string
}

const PROVIDER_BADGE: Record<string, ProviderBadgeSpec> = {
  anthropic:  { char: 'A', bg: '#d97757', title: 'Anthropic' },
  ollama:     { icon: ollamaIcon, bg: '#ffffff', title: 'Ollama' },
  openrouter: { icon: openrouterIcon, bg: 'transparent', title: 'OpenRouter' },
}

const FALLBACK_PROVIDER: ProviderBadgeSpec = { char: '?', bg: 'var(--text-faint)', title: 'Unknown provider' }

function ProviderBadge({ provider }: { provider: string }) {
  const badge = PROVIDER_BADGE[provider] ?? FALLBACK_PROVIDER
  const [faviconError, setFaviconError] = useState(false)
  const isKnown = PROVIDER_BADGE[provider] !== undefined
  // For providers not in the static map, load the favicon from the backend
  // proxy endpoint. The backend fetches the provider's root page, extracts
  // <link rel="icon">, and returns the image bytes — avoiding CORS issues.
  // On error the fallback glyph is shown.
  const faviconSrc = `/api/providers/${encodeURIComponent(provider)}/icon`

  return (
    <span
      data-testid={`provider-badge-${provider || 'unknown'}`}
      title={badge.title}
      aria-label={badge.title}
      style={{
        display: 'inline-flex',
        alignItems: 'center',
        justifyContent: 'center',
        width: 13,
        height: 13,
        borderRadius: 'var(--radius-sm)',
        fontSize: 8,
        fontWeight: 700,
        lineHeight: 1,
        color: '#fff',
        background: badge.bg,
        overflow: 'hidden',
        flexShrink: 0,
      }}
    >
      {badge.icon
        ? <img
            src={badge.icon}
            alt=""
            aria-hidden="true"
            style={{ width: '100%', height: '100%', objectFit: 'contain', display: 'block' }}
          />
        : !isKnown && !faviconError
          ? <img
              src={faviconSrc}
              alt=""
              aria-hidden="true"
              onError={() => setFaviconError(true)}
              style={{ width: '100%', height: '100%', objectFit: 'contain', display: 'block' }}
            />
          : badge.char}
    </span>
  )
}

const statusIcon: Record<TabStatus, { char: string; color: string }> = {
  running:  { char: '●', color: 'var(--success)' },       // ●
  idle:     { char: '○', color: 'var(--text-muted)' },     // ○
  exited:   { char: '✕', color: 'var(--needs-input)' },    // ✕ harness died, window present
  orphaned: { char: '✕', color: 'var(--needs-input)' },    // ✕ no live window
}

const statusLabel: Record<TabStatus, string> = {
  running: 'Running',
  idle: 'Idle',
  exited: 'Exited',
  orphaned: 'Orphaned',
}

/** Glyph + human label for the 3-state LLM-thinking indicator overlaid on
 *  live (non-dead) tabs. Distinct from the harness-liveness `tab.status`. */
const kindIcon: Record<TabStatusKind, { char: string; color: string }> = {
  'failed':      { char: '!', color: 'var(--danger, #e5534b)' },
  'thinking':    { char: '●', color: 'var(--accent-primary)' },
  'idle-unread': { char: '●', color: 'var(--accent-secondary)' },
  'idle-read':   { char: '○', color: 'var(--text-muted)' },
}

const kindLabel: Record<TabStatusKind, string> = {
  // This label feeds aria-label on the tab strip -- it is the ONLY surface
  // that exists for the not-focused case, i.e. exactly the case the
  // requirement cares about.
  'failed':      'Turn failed',
  'thinking':    'Thinking',
  'idle-unread': 'Idle Unread',
  'idle-read':   'Idle Read',
}

/** Fallback glyph for a status string the frontend does not recognize (a
 *  malformed or forward-incompatible backend status). Defensive against an
 *  out-of-union value: a lookup miss must render this neutral cue rather than
 *  crash the row. */
const FALLBACK_ICON = { char: '?', color: 'var(--text-muted)' }

/** A small inline pill used for the [raw], origin, and "edited" markers. */
function Pill({
  children,
  background = 'var(--bg-elevated)',
  color = 'var(--text-faint)',
}: {
  children: ReactNode
  background?: string
  color?: string
}) {
  return (
    <span
      className="pill"
      style={{
        background,
        color,
        fontSize: 10,
        padding: '0 4px',
        borderRadius: 'var(--radius-sm)',
      }}
    >
      {children}
    </span>
  )
}

export function TabRow({
  tab,
  label,
  selected,
  onSelect,
  onClose,
  onDismiss,
  onAcknowledge,
  onRelease,
  onSetStatus,
  sessionStatus,
  activity,
  model,
  ageText,
  repoUrl,
  agent,
  provider,
  channel,
  machine,
  fields,
}: {
  tab: TabInfo
  /** Resolved display label for this tab (session title, harness fallback,
   *  else ellipsis — never blank). Computed by the parent so every consumer
   *  agrees on the same session-join. */
  label: string
  selected: boolean
  onSelect: () => void
  onClose: () => void
  onDismiss: () => void
  onAcknowledge: () => void
  onRelease: () => void
  /** Present on session rows: the status control replaces the ✕. */
  onSetStatus?: (status: SessionStatus) => void
  /** The session's current parking status, when known. */
  sessionStatus?: SessionStatus
  activity?: SessionActivityState
  /** The model id this tab's session was started with (already
   *  shortened for display), or empty string when no model is known. */
  model?: string
  /** Coarse age pill ("now"/"Nm"/"Nh"/"Nd") rendered on the trailing edge,
   *  mirroring the Recent Sessions age pill. Empty string → no pill. */
  ageText?: string
  /** The repo URL cloned into the session's workdir, or null/empty when no
   *  repo is associated. The display name is derived from the URL. */
  repoUrl?: string | null
  /** The display name of the agent bound to this tab's session, or null/empty
   *  when no agent is active. */
  agent?: string | null
  /** The provider label (e.g. "anthropic", "ollama") extracted from the
   *  session's runtime field. Empty when unknown. Shown as a single-letter
   *  colored badge. */
  provider?: string
  /** The starting channel of this tab's session (e.g. "web", "signal",
   *  "cli"), or null/empty when no channel was recorded. */
  channel?: string | null
  /** The execution machine this tab's session runs on, or null/empty when
   *  unknown. Never null from the server on upgrade — see SessionInfo. */
  machine?: string | null
  /** Ordered list of fields to render on the second line. When omitted,
   *  defaults to provider → repo → channel. */
  fields?: TabLineField[]
}) {
  // Defensive lookup: an unknown status string (malformed backend payload)
  // must not crash the render — fall back to a neutral glyph/label.
  const icon = statusIcon[tab.status] ?? FALLBACK_ICON
  const isRawShell = tab.kind.startsWith('shell:')
  // Exited = harness process died (window still present) → offer a reserved
  // Restart + Dismiss. Orphaned = no live window → greyed row + Dismiss.
  const isExited = tab.status === 'exited'
  const isOrphaned = tab.status === 'orphaned'
  const isDead = isExited || isOrphaned
  // 3-state LLM-thinking indicator for live tabs. Derived from the
  // per-session activity stream (Thinking / Idle Unread / Idle Read). Dead
  // tabs keep the harness-liveness glyph and do NOT participate in the
  // 3-state indicator (their liveness is "gone", not "idle").
  const kind = deriveTabStatusKind(activity)
  const isThinking = kind === 'thinking'
  const kindGlyph = kindIcon[kind]
  // Resolve the repo name to display — shared helper handles the repo URL
  // and agent-name prefix fallback.
  const repoName = deriveRepoName(repoUrl ?? null, agent ?? null)
  // Adopted harnesses can be Released — Seal stops managing them without
  // killing the underlying tmux window. Distinct from Close/Dismiss, and
  // only offered on adopted rows.
  const isAdopted = tab.origin === 'adopted'

  const rowClasses = [
    'agent-row px-3 py-2',
    selected ? 'selected' : '',
    // Thinking shimmer is suppressed while stale — we hold the last icon and
    // dim instead of animating a possibly-stale liveness.
    isThinking && !tab.stale ? 'shimmer' : '',
    isOrphaned ? 'tab-orphaned' : '',
    tab.stale ? 'tab-stale' : '',
  ].filter(Boolean).join(' ')

  return (
    <div className={rowClasses} onClick={onSelect}>
      <div className="flex items-center gap-2">
        <RowIndexSlot testId={`tab-index-${tab.index}`}>{tabIndexToChar(tab.index)}</RowIndexSlot>
        <RowStatusSlot>
          {isThinking && !isDead ? (
            <ActivityDot activity="thinking" />
          ) : isDead ? (
            <span
              data-testid={`status-${tab.status}`}
              style={{ color: icon.color, fontSize: 10, lineHeight: 1 }}
            >
              {icon.char}
            </span>
          ) : (
            <span
              data-testid={`tab-kind-${kind}`}
              style={{ color: kindGlyph.color, fontSize: 10, lineHeight: 1 }}
              aria-label={kindLabel[kind]}
            >
              {kindGlyph.char}
            </span>
          )}
        </RowStatusSlot>
        <span
          className="text-sm font-medium truncate mr-auto"
          style={{ color: 'var(--text-muted)', letterSpacing: 'var(--tracking-tight)' }}
          title={label}
        >
          {label}
        </span>
        {isRawShell && <Pill>raw</Pill>}
        {tab.origin && <Pill>{tab.origin}</Pill>}
        {tab.extModified && (
          <Pill background="var(--needs-input-bg, var(--bg-elevated))" color="var(--needs-input)">
            <span aria-hidden="true">⚠ </span>edited
          </Pill>
        )}
        <span className="ml-auto flex items-center gap-1">
          {tab.attachCommand && (
            <button
              className="session-archive"
              title={`Copy attach command: ${tab.attachCommand}`}
              aria-label="Copy attach command"
              data-attach-command={tab.attachCommand}
              onClick={(e) => {
                e.stopPropagation()
                void navigator.clipboard?.writeText(tab.attachCommand!)
              }}
            >
              <svg
                width="11" height="11" viewBox="0 0 16 16" fill="none"
                stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round"
                aria-hidden="true"
              >
                <rect x="5" y="5" width="8" height="8" rx="1" />
                <path d="M3 11 V3 a1 1 0 0 1 1 -1 h7" />
              </svg>
            </button>
          )}
          {tab.extModified && (
            <button
              className="session-archive"
              title="Acknowledge the out-of-band change (clears the edited flag)"
              aria-label="Acknowledge tab"
              onClick={(e) => { e.stopPropagation(); onAcknowledge() }}
            >
              <svg
                width="11" height="11" viewBox="0 0 16 16" fill="none"
                stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round"
                aria-hidden="true"
              >
                <path d="M3 8 L7 12 L13 4" />
              </svg>
            </button>
          )}
          {isExited && (
            <button
              className="session-archive"
              title="Restart this harness (coming soon)"
              aria-label="Restart tab"
              disabled
              onClick={(e) => { e.stopPropagation() }}
            >
              <svg
                width="11" height="11" viewBox="0 0 16 16" fill="none"
                stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round"
                aria-hidden="true"
              >
                <path d="M13 8 a5 5 0 1 1 -1.5 -3.5" />
                <path d="M13 2 v3 h-3" />
              </svg>
            </button>
          )}
          {isDead && (
            <button
              className="session-archive"
              title="Dismiss this row (the session stays in Recent Sessions)"
              aria-label="Dismiss tab"
              onClick={(e) => { e.stopPropagation(); onDismiss() }}
            >
              <svg
                width="11" height="11" viewBox="0 0 16 16" fill="none"
                stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round"
                aria-hidden="true"
              >
                <path d="M3 8 h10" />
              </svg>
            </button>
          )}
          {isAdopted && (
            <button
              className="session-archive"
              title="Release this adopted harness (stops managing it; does NOT kill the tmux window)"
              aria-label="Release tab"
              onClick={(e) => { e.stopPropagation(); onRelease() }}
            >
              <svg
                width="11" height="11" viewBox="0 0 16 16" fill="none"
                stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round"
                aria-hidden="true"
              >
                <path d="M6 3 H4 a1 1 0 0 0 -1 1 v8 a1 1 0 0 0 1 1 h8 a1 1 0 0 0 1 -1 v-2" />
                <path d="M9 7 L14 2" />
                <path d="M10 2 h4 v4" />
              </svg>
            </button>
          )}
          {/* The status control REPLACES the ✕ on session-backed rows: the
              ✕ dropped the session into Recent, ordered by recency, which is
              the "out of my mind" problem this feature exists to fix. Harness
              rows (no session id) keep the ✕ — they have no status to set.

              `Recent` is the first menu item, so closing to Recent is still
              one selection away; the extra interaction is the accepted cost of
              decision 3. */}
          {onSetStatus ? (
            <StatusMenu
              current={sessionStatus}
              onSetStatus={onSetStatus}
              label={label}
              testId={`tab-status-${tab.index}`}
            />
          ) : (
            <button
              className="session-archive"
              title="Close tab"
              aria-label="Close tab"
              onClick={(e) => { e.stopPropagation(); onClose() }}
            >
              <svg
                width="11" height="11" viewBox="0 0 16 16" fill="none"
                stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round"
                aria-hidden="true"
              >
                <path d="M4 4 L12 12" />
                <path d="M12 4 L4 12" />
              </svg>
            </button>
          )}
        </span>
        {ageText && <span className="pill token-count">{ageText}</span>}
      </div>
      <div
        className="text-xs mt-0.5 flex items-center gap-1"
        style={{ color: 'var(--text-muted)', lineHeight: 'var(--leading-tight)', marginLeft: ROW_SECOND_LINE_INDENT_PX }}
        data-testid={`tab-status-label-${tab.index}`}
      >
        {isDead ? (
          <>
            {statusLabel[tab.status] ?? tab.status}
            {model && (
              <>
                <span style={{ color: 'var(--text-faint)' }}>·</span>
                <span style={{ color: 'var(--text-faint)' }}>{model}</span>
              </>
            )}
          </>
        ) : (
          renderConfigurableLine(fields ?? DEFAULT_FIELDS, {
            provider: provider ?? '',
            model: model ?? '',
            repoName,
            repoUrl: repoUrl ?? null,
            channel: channel ?? null,
            agent: agent ?? null,
            // Always present from the server (never null on upgrade), so this
            // is the only field that never yields a blank column.
            machine: machine ?? null,
          })
        )}
      </div>
    </div>
  )
}

export function ActiveTabs({
  tabs,
  selectedId,
  sessionActivity,
  tabModel,
  tabLabel,
  tabAgeText,
  tabRepoUrl,
  tabAgent,
  tabProvider,
  tabChannel,
  tabMachine,
  fields,
  onSelectTab,
  onNewTab,
  onCloseTab,
  onDismiss,
  onAcknowledge,
  onRelease,
  onSetStatus,
  statusOf,
}: {
  tabs: TabInfo[]
  selectedId: string | null
  sessionActivity?: Record<string, SessionActivityState>
  /** Resolve a tab to its display label (session title, harness fallback,
   *  else ellipsis). Centralized by the parent so all tab-label consumers
   *  agree. */
  tabLabel: (tab: TabInfo) => string
  /** Resolve a tab to the shortened model id its session was started with,
   *  or empty string when no model is known (no session, or session with
   *  no model). Centralized by the parent so Active Tabs and Running
   *  Harnesses agree. */
  tabModel: (tab: TabInfo) => string
  /** Resolve a tab to its coarse age pill text ("now"/"Nm"/"Nh"/"Nd"), or
   *  empty string when no age basis is available (no pill rendered).
   *  Centralized by the parent so Active Tabs and Running Harnesses agree
   *  with the Recent Sessions age pill. */
  tabAgeText: (tab: TabInfo) => string
  /** Resolve a tab to the repo URL cloned into its session's workdir, or
   *  null when no repo is associated. Centralized by the parent so Active
   *  Tabs and Running Harnesses agree. */
  tabRepoUrl: (tab: TabInfo) => string | null
  /** Resolve a tab to the display name of its session's bound agent, or
   *  null when no agent is active. */
  tabAgent: (tab: TabInfo) => string | null
  /** Resolve a tab to the provider label (e.g. "anthropic") extracted from
   *  its session's runtime field, or empty string when unknown. */
  tabProvider: (tab: TabInfo) => string
  /** Resolve a tab to the starting channel (e.g. "web", "signal", "cli")
   *  of its session, or null when no channel was recorded. */
  tabChannel: (tab: TabInfo) => string | null
  /** Resolve a tab to its session's execution machine name, or null when
   *  unknown. Never null on upgrade — see SessionInfo. */
  tabMachine: (tab: TabInfo) => string | null
  /** Ordered list of fields to render on each tab's second line. */
  fields: TabLineField[]
  onSelectTab: (index: number) => void
  onNewTab: () => void
  onCloseTab: (index: number) => void
  onDismiss: (index: number) => void
  onAcknowledge: (index: number) => void
  onRelease: (index: number) => void
  /** Set the backing session's parking status (closes its tab). */
  onSetStatus?: (id: string, status: SessionStatus) => void
  /** Resolve a tab to its backing session's parking status, when known. */
  statusOf?: (tab: TabInfo) => SessionStatus | undefined
}) {
  return (
    <>
      <div
        className="px-3 py-1.5 flex items-center justify-between"
        style={{ color: 'var(--text-primary)' }}
      >
        <span
          className="text-xs font-semibold uppercase"
          style={{ letterSpacing: '0.08em' }}
        >
          Active Tabs
        </span>
        <button
          type="button"
          className="btn btn-ghost flex items-center justify-center"
          style={{ width: 22, height: 22, padding: 0, fontSize: 14, lineHeight: 1 }}
          onClick={onNewTab}
          aria-label="New tab"
          title="New tab"
        >
          +
        </button>
      </div>
      {tabs.map((tab) => (
        <TabRow
          key={tab.index}
          tab={tab}
          label={tabLabel(tab)}
          selected={selectedId === `tab:${tab.index}`}
          onSelect={() => onSelectTab(tab.index)}
          onClose={() => onCloseTab(tab.index)}
          onDismiss={() => onDismiss(tab.index)}
          onSetStatus={tab.session_id && onSetStatus
            ? (st) => onSetStatus(tab.session_id!, st)
            : undefined}
          sessionStatus={statusOf?.(tab)}
          onAcknowledge={() => onAcknowledge(tab.index)}
          onRelease={() => onRelease(tab.index)}
          activity={tab.session_id ? sessionActivity?.[tab.session_id] : undefined}
          model={tabModel(tab)}
          ageText={tabAgeText(tab)}
          repoUrl={tabRepoUrl(tab)}
          agent={tabAgent(tab)}
          provider={tabProvider(tab)}
          channel={tabChannel(tab)}
          machine={tabMachine(tab)}
          fields={fields}
        />
      ))}
    </>
  )
}
