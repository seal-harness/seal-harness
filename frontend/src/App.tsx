import { useState, useEffect, useCallback, useMemo, useRef } from 'react'
import { TopBar, type TopSection } from './components/TopBar'
import { Sidebar } from './components/Sidebar'
import type { StatusSection } from './types/stream'
import type { SessionStatus } from './types'
import { ChatArea } from './components/ChatArea'
import { HarnessControls } from './components/HarnessControls'
import { NewTabComposer } from './components/NewTabComposer'
import { AgentsView } from './components/AgentsView'
import { ProvidersView } from './components/ProvidersView'
import { SkillsView } from './components/SkillsView'
import { ReposView } from './components/ReposView'
import { CronView } from './components/CronView'
import { MachinesView } from './components/MachinesView'
import { SecretsView } from './components/SecretsView'
import { AccessView } from './components/AccessView'
import { ChannelsView } from './components/ChannelsView'
import { FilesView } from './components/FilesView'
import { PerfOverlay } from './components/PerfOverlay'
import { startMemoryMonitor, rateLimitedLog, detectLoop } from './lib/diag'
import { useTranscriptMessages } from './hooks/useTranscriptMessages'
import {
  useSendMessage,
  useSessionAgents,
  useTabs,
  useRecentSessions,
  useArchivedSessions,
  useListsPoll,
  setSessionStatus,
  setSessionDescription,
  setSessionAgent,
  setSessionPrompt,
  setSessionSealFrontMatter,
  fetchDefaultAgent,
  closeTab,
  createTab,
  dismissTab,
  acknowledgeTab,
  releaseHarness,
  destroyHarness,
  answerQuestion,
  answerQuestionText,
  cancelQuestion,
  stopSession,
  type SendResult,
  type NewTabResponse,
} from './hooks/useApi'
import { useListsStream } from './hooks/useListsStream'
import { useNewTabSpec } from './hooks/useNewTabSpec'
import { useTranscriptStream } from './hooks/useTranscriptStream'
import { useSessionActivityStream } from './hooks/useSessionActivityStream'
import type { Agent, AgentStatus, Message, SessionInfo, TabInfo } from './types'
import { findSession, tabDisplayLabel } from './types'

// ── URL ↔ selectionId helpers ───────────────────────────────────────────

/** Parse the current URL path into a selectedId, or null for root.
 *  Accepts `/tab/<index>` and `/session/<id>` (and `/harness/<id>` for
 *  forward-compat). */
function selectedIdFromPath(): string | null {
  if (typeof window === 'undefined') return null
  const path = window.location.pathname
  const m = path.match(/^\/(harness|session|tab)\/(.+)$/)
  if (m) return `${m[1]}:${m[2]}`
  return null
}

/** Parse the top-level section from the URL path. `/agents` → 'agents',
 *  `/skills` → 'skills'; everything else (including the root and the
 *  session/tab/harness routes) → 'sessions'. */
function sectionFromPath(): TopSection {
  if (typeof window === 'undefined') return 'sessions'
  const path = window.location.pathname
  if (path === '/providers' || path.startsWith('/providers/')) return 'providers'
  if (path === '/channels' || path.startsWith('/channels/')) return 'channels'
  if (path === '/agents' || path.startsWith('/agents/')) return 'agents'
  if (path === '/skills' || path.startsWith('/skills/')) return 'skills'
  if (path === '/repos' || path.startsWith('/repos/')) return 'repos'
  if (path === '/cron' || path.startsWith('/cron/')) return 'cron'
  if (path === '/machines' || path.startsWith('/machines/')) return 'machines'
  if (path === '/secrets' || path.startsWith('/secrets/')) return 'secrets'
  if (path === '/files' || path.startsWith('/files/')) return 'files'
  if (path === '/access' || path.startsWith('/access/')) return 'access'
  return 'sessions'
}

/** Convert a selectedId back to a URL path. */
function pathFromSelectedId(selectedId: string | null): string {
  if (!selectedId) return '/'
  const [type, ...rest] = selectedId.split(':')
  return `/${type}/${rest.join(':')}`
}

/** Convert a top-level section to a URL path. */
function pathFromSection(section: TopSection): string {
  if (section === 'sessions') return '/'
  return `/${section}`
}

/** Extract the focused session id from a selection. `session:<id>` → that
 *  id; `tab:<index>` → the tab's `session_id` (looked up in `tabs`). */
function sessionIdFromSelection(
  selectedId: string | null,
  tabs: TabInfo[],
): string | null {
  if (!selectedId) return null
  const [type, ...rest] = selectedId.split(':')
  if (type === 'session') return rest.join(':')
  if (type === 'tab') {
    const tabIndex = parseInt(rest.join(':'), 10)
    const tab = tabs.find((t) => t.index === tabIndex)
    return tab?.session_id ?? null
  }
  return null
}

// ── Display agent derivation ─────────────────────────────────────────────

/** Resolve a display agent for the ChatArea header from the current
 *  selection. A tab selection reads the backing session's title (parity with
 *  the sidebar); a session selection prefers the agent name, then the model
 *  id, then the session id. The status mirrors the tab/session liveness. */
function deriveAgent(
  selectedId: string,
  tabs: TabInfo[],
  sessions: SessionInfo[],
  archivedSessions: SessionInfo[],
  tabSessions: SessionInfo[],
): Agent | null {
  const [type, ...rest] = selectedId.split(':')
  const id = rest.join(':')

  if (type === 'tab') {
    const tabIndex = parseInt(id, 10)
    const tab = tabs.find((t) => t.index === tabIndex)
    if (!tab) return null
    const status: AgentStatus =
      tab.status === 'running' ? 'thinking'
      : tab.status === 'idle' ? 'idle'
      : 'completed'
    return {
      id: `tab:${tab.index}`,
      name: tabDisplayLabel(tab, findSession(tab.session_id, sessions, archivedSessions, tabSessions)),
      status,
      tokenCount: '',
    }
  }

  if (type === 'session') {
    const s = sessions.find((row) => row.id === id)
    if (!s) return null
    const displayName = s.agent ?? (s.model && s.model.length > 0 ? s.model : s.id)
    return {
      id: `session:${s.id}`,
      name: displayName,
      status: 'completed',
      tokenCount: '',
      description: s.model,
    }
  }

  return null
}

// ── Slash-bubble handling ────────────────────────────────────────────────

/** A transient slash-command output bubble. `kind:"slash"` send responses
 *  add NO transcript entry, so each bubble is held in App state (keyed + ordered
 *  by its send `seq`) and spliced into the rendered messages at the
 *  position the command occupied in the conversation flow (captured as the
 *  transcript length when the response arrived). This keeps each bubble
 *  in its original position — no reordering when new entries arrive.
 *  These never persist — they vanish on reload or session switch. */
interface SlashBubble {
  id: string
  text: string
  at: number       // send seq (ordering among multiple slash bubbles)
  insertAt: number // transcript-messages length when the response arrived
  /** Header title of the bubble: "Command output" for a slash command, or
   *  "Answer" for an ASK_HUMAN answer the gateway consumed (kind:"answer"). */
  title: string
  /** The muted italic tag after the title. Both kinds are ephemeral: they
   *  never enter the transcript and vanish on reload. */
  label: string
}

// ── App ──────────────────────────────────────────────────────────────────

const DEFAULT_AGENT: Agent = { id: 'seal', name: 'Seal Harness', status: 'idle', tokenCount: '0' }

export default function App() {
  // ── List streams ──────────────────────────────────────────────────────
  // 3-tier precedence (W7):
  //   1. WS `lists` frame (primary) — `wsLists.received` flips true on the
  //      first frame (even if empty). When live, all four fields come from
  //      the WS frame and ALL REST polling hooks are disabled (zero XHRs).
  //   2. Else `useListsPoll()` (GET /api/lists) is the REST fallback —
  //      polls every 3s when WS is not live AND /api/lists is not in error.
  //      The first poll is delayed by WS_GRACE_MS (500 ms) on initial mount
  //      so the REST endpoint is not hit while WS is still connecting.
  //      when WS is not live AND /api/lists is not in error.
  //   3. Else (older server without /api/lists) the legacy three-poll
  //      hooks (useTabs/useRecentSessions/useArchivedSessions) are the
  //      final fallback.
  const wsLists = useListsStream()
  const refreshLists = wsLists.refresh
  // wsLive tracks whether the WS `lists` frame is delivering data. The hook's
  // `received` flag flips on the first frame regardless of content (a quiet
  // server sends empty arrays), so REST polling stops the moment WS connects.
  const wsLive = wsLists.received

  // ── Fallback polling (only when WS is NOT live) ──────────────────────
  // When WS is delivering `lists` frames, all REST polling hooks are
  // disabled — zero XHRs. When WS drops or hasn't connected yet, the
  // fallback hooks poll every 3s. The 3-tier precedence:
  //   1. WS `lists` frame (primary) — wsLive = true
  //   2. GET /api/lists (REST fallback) — !wsLive && !polledLists.error
  //   3. Legacy 3-poll hooks (final fallback) — !wsLive && polledLists.error
  const polledLists = useListsPoll(wsLive)
  const usePollLists = !wsLive && !polledLists.error
  // Legacy hooks are only needed when /api/lists is unavailable (older
  // server). When usePollLists is true, /api/lists is the source. When
  // wsLive is true, WS is the source and ALL polling is disabled.
  const legacyDisabled = wsLive || usePollLists
  const polledTabs = useTabs(legacyDisabled)
  const polledRecent = useRecentSessions(legacyDisabled)
  const polledArchived = useArchivedSessions(legacyDisabled)
  // Optimistic first-message-snippet overlay keyed by session id. Uses a
  // ref (not state) so handleSend always sees the current map — no stale
  // closures. A companion state counter forces re-renders when the ref
  // changes so applySnippet picks up the new value.
  const snippetOverridesRef = useRef<Map<string, string>>(new Map())
  const [, forceSnippetRerender] = useState(0)
  const snippetOverrides = snippetOverridesRef.current
  const tabs = wsLive ? wsLists.tabs
    : usePollLists ? polledLists.tabs
    : polledTabs.tabs
  const rawSessions0 = wsLive ? wsLists.recentSessions
    : usePollLists ? polledLists.recentSessions
    : polledRecent.sessions
  const statusSections0: StatusSection[] = wsLive ? wsLists.statusSections
    : usePollLists ? polledLists.statusSections
    : []
  const archivedSessions0 = wsLive ? wsLists.archivedSessions
    : usePollLists ? polledLists.archivedSessions
    : polledArchived.sessions
  const tabSessions0 = wsLive ? wsLists.tabSessions
    : usePollLists ? polledLists.tabSessions
    : []
  // Auto-clear: when the backend provides a non-null firstMessageSnippet
  // for a session that has an override, delete the override from the ref
  // and force a re-render. This retires the optimistic fill so it can
  // never clobber the backend's value on a future lists frame.
  useEffect(() => {
    const toClear: string[] = []
    for (const list of [rawSessions0, archivedSessions0, tabSessions0]) {
      for (const s of list) {
        if (s.firstMessageSnippet && snippetOverridesRef.current.has(s.id)) toClear.push(s.id)
      }
    }
    if (toClear.length > 0) {
      for (const id of toClear) snippetOverridesRef.current.delete(id)
      forceSnippetRerender((n) => n + 1)
      console.log('[snippet] auto-cleared overrides', toClear)
    }
  }, [rawSessions0, archivedSessions0, tabSessions0])
  const applySnippet = (list: SessionInfo[]): SessionInfo[] =>
    snippetOverrides.size === 0 ? list : list.map((s) => {
      const ov = snippetOverrides.get(s.id)
      return ov && !s.description && !s.autoSummary && !s.firstMessageSnippet
        ? { ...s, firstMessageSnippet: ov }
        : s
    })
  const rawSessions = applySnippet(rawSessions0)
  // Parking-status overrides, keyed by session id. DROP-ON-CONFIRM, unlike
  // archivedOptimistically above: the override is retired the moment the
  // server reports the session at the overridden status. A never-cleared
  // override would let any later divergence (a second client, a restart, a
  // rollback) subtract the session from every section — rendered nowhere and
  // unrecoverable until remount.
  const [statusOverrides, setStatusOverrides] = useState<Map<string, SessionStatus>>(() => new Map())
  // Every session from the parking groups, flattened — so a parked session
  // resolves its title / agent / model exactly like a Recent one. Without this
  // a session selected from Backlog renders headerless: findSession returns
  // undefined and the chat header, agent picker and model dropdown all go
  // blank.
  const statusSessions = useMemo(
    () => (statusSections0 ?? []).flatMap((s) => s.sessions),
    [statusSections0],
  )
  // Retire overrides the server has confirmed. Runs on every snapshot.
  useEffect(() => {
    if (statusOverrides.size === 0) return
    setStatusOverrides((prev) => {
      const next = new Map(prev)
      let changed = false
      for (const [id, want] of prev) {
        const got = statusSessions.find((s) => s.id === id)?.sessionStatus
        if (got === want) { next.delete(id); changed = true }
      }
      return changed ? next : prev
    })
  }, [statusSessions, statusOverrides.size])
  const archivedSessions = applySnippet(archivedSessions0)
  const tabSessions = applySnippet(tabSessions0)
  // Thinking-session hydration set for the sidebar (so a refresh mid-turn
  // does not blank the indicator). Sourced from the active list provider
  // (WS when live, else the REST poll). Empty for the legacy three-poll
  // fallback (older servers without /api/lists).
  const thinkingSessionIds = wsLive ? wsLists.thinkingSessionIds
    : usePollLists ? polledLists.thinkingSessionIds
    : []

  // ── Selection ─────────────────────────────────────────────────────────
  const [section, setSection] = useState<TopSection>(sectionFromPath)
  const [selectedId, setSelectedId] = useState<string | null>(selectedIdFromPath)
  const [selectedAgent, setSelectedAgent] = useState<string | null>(null)
  // Tracks the previous isDefault agent name so the default-resolution
  // effect only overrides the selection when the isDefault entry is NEW
  // (e.g. the repo agents-md arriving after SETUP_REPO), not on every
  // agents re-broadcast (which would clobber an explicit user choice).
  const prevDefaultRef = useRef<string | null>(null)
  const [customPromptFile, setCustomPromptFile] = useState<{ name: string; content: string } | null>(null)
  // The "Add Seal Harness front matter" toggle's state for the focused
  // session. The backend owns the truth (session.json); this mirrors it so
  // the checkbox reflects the current setting immediately on toggle.
  const [sealFrontMatter, setSealFrontMatter] = useState(true)
  // Optimistic override for the front-matter toggle, keyed by session id.
  // Without it, a lists frame that was already in flight when the user
  // clicked would carry the pre-toggle value and snap the checkbox back.
  // The override wins until the server's value for that session arrives.
  const [frontMatterOverrides, setFrontMatterOverrides] = useState<Map<string, boolean>>(() => new Map())

  // Optimistic strip: hide an archived session from the sidebar immediately.
  // Written by the status menu's Archived entry (see handleSetSessionStatus);
  // `setArchivedOptimistically` is used there.
  const [archivedOptimistically, setArchivedOptimistically] = useState<Set<string>>(() => new Set())
  const sessions = useMemo(
    () => rawSessions.filter((s) => !archivedOptimistically.has(s.id)),
    [rawSessions, archivedOptimistically],
  )

  // Optimistic description-edit overlay so the chat header doesn't flicker
  // back to the fallback while the next WS frame arrives.
  const [descriptionOverrides, setDescriptionOverrides] = useState<Map<string, string>>(() => new Map())

  // ── Composer state ────────────────────────────────────────────────────
  const [composerOpen, setComposerOpen] = useState(false)
  // Branch state: the PARENT SESSION id (what the wire wants) plus the
  // conversation anchor. The row's entryId is deliberately NOT stored — it
  // is a render index, and putting it in `branch_from` is the original bug.
  // A ref (not state) so the shared composer hook can read it at submit
  // time without re-creating the hook.
  const branchModeRef = useRef(false)
  const [branchParentSid, setBranchParentSid] = useState<string | undefined>(undefined)
  const [branchConvLen, setBranchConvLen] = useState<number | undefined>(undefined)
  // `newTabFocusTick` is no longer needed (composer is a standalone pane),
  const [newTabFocusTick, setNewTabFocusTick] = useState(0)

  // The shared composer spec — used by the NewTabComposer so the
  // provider/model selection + persisted
  // last-options are consistent. Constructed unconditionally (the hook
  // loads providers/models on mount regardless of which composer opens).
  // ── Diagnostic: start memory monitor on mount ──
  useEffect(() => { startMemoryMonitor() }, [])

  const composerSpec = useNewTabSpec({ branchModeRef })

  // ── Preserve the focused session across tab-list mutations ──────────────
  // When the backend removes a tab above the focused one it compacts the
  // remaining tab indices, so a `tab:<idx>` selection goes stale — it would
  // either point at a different tab or resolve to nothing. Track the focused
  // tab's session_id; on the next tabs update, re-select that session's new
  // tab index (or fall back to `session:<id>` if the tab was closed but the
  // session survives). This preserves the displayed transcript across a
  // sibling close.
  const pinnedSessionIdRef = useRef<string | null>(null)
  // Track the selectedId we last pinned for. When `tabs` mutates but the
  // selection is unchanged (a backend compact/close), we MUST NOT re-read the
  // tab at the old index — that index now holds a different session, and
  // overwriting the pin would defeat the re-selection below.
  const lastPinnedSelectedIdRef = useRef<string | null>(null)
  useEffect(() => {
    if (selectedId === lastPinnedSelectedIdRef.current) return
    lastPinnedSelectedIdRef.current = selectedId
    if (!selectedId?.startsWith('tab:')) {
      pinnedSessionIdRef.current = null
      return
    }
    const idx = parseInt(selectedId.slice('tab:'.length), 10)
    const t = tabs.find((tab) => tab.index === idx)
    pinnedSessionIdRef.current = t?.session_id ?? null
  }, [selectedId, tabs])

  // ── Resolve focused session ────────────────────────────────────────────
  // Fall back to the pinned session id when a `tab:<idx>` selection goes
  // stale (the backend compacted the tab list but the re-selection effect
  // below hasn't run yet for this render). Without the fallback,
  // `currentSessionId` would momentarily be `null`, clearing the transcript
  // and forcing a re-fetch + "Loading..." flash even though the focused
  // session never changed. The pin holds the session id across that window.
  let currentSessionId = sessionIdFromSelection(selectedId, tabs)
  if (currentSessionId === null && selectedId?.startsWith('tab:')) {
    currentSessionId = pinnedSessionIdRef.current
  }

  // Session-scoped agent defs (workdir ⊕ user, workdir-wins). When a session
  // is focused, fetches /api/sessions/:id/agents (repo-local defs surface);
  // otherwise fetches /api/agents (the global user store). Called
  // unconditionally after `currentSessionId` is resolved (rules-of-hooks).
  const { agents } = useSessionAgents(currentSessionId)

  // ── Transcript: HTTP seed + live WS tail, merged ──────────────────────
  // `useTranscriptStream` is the SOLE source of transcript entries. It
  // performs the HTTP seed fetch + the WS subscription + the merge, so we
  // do NOT also call `useTranscript` (which would fire a DUPLICATE 257KB
  // fetch on every tab click). The `loading` flag and `refresh` action
  // are exposed by the stream hook.
 const { entries: streamEntries, pendingQuestions, loading, hasMore, loadingMore, loadOlder, loadFromBeginning, loadLatest, isViewingLatest, status: streamStatus, lastError: streamError, reconnectAttempts: streamReconnectAttempts, reconnectNow: streamReconnectNow } = useTranscriptStream(currentSessionId)
  const { sessions: sessionActivity } = useSessionActivityStream(currentSessionId, undefined, thinkingSessionIds)
  const entries = streamEntries

  const { send, sending, resetSending } = useSendMessage(currentSessionId)

  // ── Pending optimistic message + slash bubbles ────────────────────────
  const [pendingMessage, setPendingMessage] = useState<string | null>(null)
  const [pendingMessageModel, setPendingMessageModel] = useState<string | null>(null)
  const entryCountAtSend = useRef(0)
  const [slashBubbles, setSlashBubbles] = useState<SlashBubble[]>([])
  const seqRef = useRef(0)

  // Clear slash bubbles on session switch so a prior session's command
  // output never bleeds into another's view.
  useEffect(() => { setSlashBubbles([]) }, [currentSessionId])

  // Clear the optimistic pending message on session switch so a prior
  // session's in-flight user message + thinking indicator never bleeds
  // into another session's transcript view.
  useEffect(() => { setPendingMessage(null); setPendingMessageModel(null) }, [currentSessionId])

  // ── Per-session model override (frontend-only, never persisted) ────────
  const [modelOverride, setModelOverride] = useState<string | null>(null)
  useEffect(() => { setModelOverride(null) }, [currentSessionId])

  // Reset the selected agent whenever the focused session changes so the
  // SessionSetup dropdown re-resolves to the configured default agent (or
  // the session's bound agent) instead of inheriting the previous
  // session's selection. The default-agent effect below re-runs on the
  // next render once `agents` is available.
  useEffect(() => { setSelectedAgent(null); prevDefaultRef.current = null }, [currentSessionId])

  // Initialize selectedAgent from the default agent once agents load. When
  // a session is focused, the `agents` list is the session-scoped union
  // (workdir ⊕ user) and `isDefault` reflects the precedence (repo
  // agents.md > user default_agent > none) — so we read it directly. When no
  // session is focused, `agents` is the global user store and we consult
  // GET /api/agents/default (the user-configured default) so a just-changed
  // default is reflected immediately (the polled list may lag by up to
  // POLL_INTERVAL).
  //
  // The effect re-runs when `agents` changes so the repo agents-md (which
  // arrives AFTER the async SETUP_REPO clone, via the onAgentDefsChanged
  // broadcast) overrides the initial fallback selection. To avoid
  // clobbering an explicit user choice, the override only fires when the
  // isDefault entry is NEW (wasn't in the previous agents list) — tracked
  // via prevDefaultRef. Once the user explicitly picks an agent, subsequent
  // isDefault re-arrivals (e.g. WS invalidation) don't override it.
  useEffect(() => {
    if (agents.length === 0) return
    const def = agents.find((a) => a.isDefault)
    const defName = def?.name ?? null
    if (currentSessionId) {
      // Session-scoped: trust the endpoint's isDefault (repo agents.md
      // > user default_agent > none).
      if (defName) {
        // Select the isDefault entry when it's new (just arrived) or when
        // nothing is selected yet. Don't clobber an explicit user choice
        // when the isDefault entry is unchanged (a stale re-broadcast).
        // When the isDefault entry is NEW, also bind it to the backend so
        // its system prompt is injected on turn one (mirrors handleAgentChange).
        if (prevDefaultRef.current !== defName || selectedAgent === null) {
          if (selectedAgent !== defName) {
            setSelectedAgent(defName)
            void setSessionAgent(currentSessionId, defName)
          }
        }
      } else if (selectedAgent === null) {
        // No isDefault yet (workdir still empty): pick a fallback.
        setSelectedAgent(agents[0]?.name ?? null)
      }
      prevDefaultRef.current = defName
      return
    }
    // Global: consult the configured default via the dedicated endpoint.
    if (selectedAgent !== null) return
    let cancelled = false
    void (async () => {
      const defId = await fetchDefaultAgent()
      if (cancelled) return
      const d = defId ? agents.find((a) => a.name === defId) : undefined
      setSelectedAgent(d?.name ?? agents[0]?.name ?? null)
    })()
    return () => { cancelled = true }
  }, [agents, selectedAgent, currentSessionId])

  // Apply an agent change for the focused session: update local state AND
  // persist the binding to the backend so the next /send turn picks up the
  // new system prompt. The backend clears any one-off file override
  // (smSystemOverride) atomically when binding an agent, so we only fire
  // this single PUT. Best-effort; a failure is logged but the local state
  // still updates so the UI stays responsive.
  const handleAgentChange = useCallback((agent: string) => {
    setSelectedAgent(agent)
    if (currentSessionId) void setSessionAgent(currentSessionId, agent || null)
  }, [currentSessionId])

  // Apply a one-off agent-file upload (or clear local state) for the
  // focused session.
  //
  // Upload (file non-null): persist the file content as the session's
  // system-prompt override (PUT /api/sessions/:id/prompt). The backend
  // atomically clears the bound agent (smAgent) so the sidebar drops the
  // stale "agent X" label, and sets smAgentName to the file's frontmatter
  // id (or the filename fallback when no frontmatter id is present) so
  // the sidebar shows the uploaded agent's identity. Only this single
  // PUT is fired.
  //
  // Clear (file null): NO PUT is fired here — clearing the override is
  // always paired with re-binding an agent (the Remove button and the
  // dropdown's onChange both call onAgentChange, whose PUT /agent
  // atomically clears the override via the backend's mutual-exclusion
  // rule). Firing a separate PUT /prompt here would race that PUT /agent.
  // We only reset local state so the upload pane re-renders.
  const handleCustomPromptFile = useCallback((file: { name: string; content: string } | null) => {
    setCustomPromptFile(file)
    if (!currentSessionId) return
    if (file) {
      // Pass the filename as the optional `name` arg — the backend uses
      // it as the smAgentName fallback when the file has no frontmatter id.
      void setSessionPrompt(currentSessionId, file.content, file.name)
      // Mirror the backend's mutual-exclusion locally so the dropdown
      // immediately reflects the cleared binding (the WS lists broadcast
      // arrives a moment later).
      setSelectedAgent(null)
    }
  }, [currentSessionId])

  // Apply a change to the "Add Seal Harness front matter" toggle: persist
  // it to the session (PUT /api/sessions/:id/seal-front-matter) and update
  // the local state so the checkbox responds immediately. The setting
  // takes effect on the next turn — the system prompt is resolved per turn.
  const handleSealFrontMatterChange = useCallback((enabled: boolean) => {
    setSealFrontMatter(enabled)
    if (!currentSessionId) return
    // Record the choice as an override so an in-flight lists frame
    // carrying the pre-toggle value doesn't snap the checkbox back.
    setFrontMatterOverrides((prev) => {
      const next = new Map(prev)
      next.set(currentSessionId, enabled)
      return next
    })
    void setSessionSealFrontMatter(currentSessionId, enabled)
  }, [currentSessionId])

  const syncPath = useCallback((id: string | null) => {
    if (typeof window !== 'undefined') {
      window.history.pushState(null, '', pathFromSelectedId(id))
    }
  }, [])

  // Re-selection effect: after a backend compact/close the `tab:<idx>`
  // selection resolves to a different session (or nothing). Re-select the
  // pinned session's new tab index, or fall back to `session:<id>` when the
  // tab is gone but the session survives in Recent Sessions.
  useEffect(() => {
    const pinned = pinnedSessionIdRef.current
    if (!pinned || !selectedId?.startsWith('tab:')) return
    const idx = parseInt(selectedId.slice('tab:'.length), 10)
    const current = tabs.find((tab) => tab.index === idx)
    // Still resolves to the pinned session → nothing to do.
    if (current?.session_id === pinned) return
    // Find the tab now carrying the pinned session and re-select its index.
    const moved = tabs.find((tab) => tab.session_id === pinned)
    if (moved) {
      const newId = `tab:${moved.index}`
      setSelectedId(newId)
      syncPath(newId)
    } else {
      // The pinned tab is gone → keep the session's transcript on screen by
      // selecting it as a bare session (it lives on in Recent Sessions).
      const newId = `session:${pinned}`
      setSelectedId(newId)
      syncPath(newId)
    }
  }, [tabs, selectedId, syncPath])

  const syncSection = useCallback((s: TopSection) => {
    if (typeof window !== 'undefined') {
      // When switching back to the sessions section, preserve the
      // currently-focused session/tab in the URL instead of resetting
      // to '/'. This prevents the session header buttons (Copy ID,
      // Open workdir) from disappearing when toggling Files → Sessions.
      const target = s === 'sessions' && selectedId
        ? pathFromSelectedId(selectedId)
        : pathFromSection(s)
      window.history.pushState(null, '', target)
    }
  }, [selectedId])

  const handleSectionChange = useCallback((s: TopSection) => {
    setSection(s)
    syncSection(s)
  }, [syncSection])

  useEffect(() => {
    if (typeof window === 'undefined') return
    const onPopState = () => {
      setSection(sectionFromPath())
      setSelectedId(selectedIdFromPath())
    }
    window.addEventListener('popstate', onPopState)
    return () => window.removeEventListener('popstate', onPopState)
  }, [])

  // ── Send routing ──────────────────────────────────────────────────────
  // A `kind:"slash"` send response adds no transcript entry: render a
  // transient bubble and clear the optimistic spinner. When the slash
  // command mints a fresh session (e.g. /new), `session_id` is set and the
  // SPA navigates to it so the new session becomes the focused one.
  //
  // `kind:"answer"` needs the same treatment for the same reason: the
  // backend consumed the message as the reply to a pending ASK_HUMAN
  // question and started no turn, so the transcript-driven clear below
  // would never fire and the message would sit in a permanent "thinking"
  // state. The response carries a ready-made `✓ <answer>` confirmation.
  //
  // Any other kind falls through to the transcript-driven clear path.
  // Returns true when the caller must NOT keep a pending spinner.
  // Ref that mirrors the current transcript-messages count so
  // `handleSendResult` can capture the insert position for a slash bubble
  // without adding `transcriptMessages` to its dependency array (which
  // would recreate the callback on every transcript change and risk stale
  // closures in `handleSend`).
  const transcriptMsgCountRef = useRef(0)

  const handleSendResult = useCallback((res: SendResult | null, seq: number): boolean => {
    if (res && (res.kind === 'slash' || res.kind === 'answer')) {
      const isAnswer = res.kind === 'answer'
      setSlashBubbles((b) => [...b, {
        id: `slash-${seq}`,
        text: res.response,
        at: seq,
        insertAt: transcriptMsgCountRef.current,
        title: isAnswer ? 'Answer' : 'Command output',
        label: isAnswer ? 'sent as the answer — not saved' : 'command output — not saved',
      }])
      setPendingMessage(null)
      setPendingMessageModel(null)
      // /new swaps the backend's active session; navigate the SPA to it so
      // the chat input wires up to the new session.
      if (res.session_id) {
        const id = `session:${res.session_id}`
        setSelectedId(id)
        syncPath(id)
      }
      return true
    }
    return false
  }, [syncPath])

  const transcriptMessages = useTranscriptMessages(entries, currentSessionId)
  // ── Diagnostic: log transcript message count changes ──
  rateLimitedLog('App.transcriptMessages', 2000, () =>
    `count=${transcriptMessages.length} entries=${entries.length} sid=${currentSessionId ?? 'null'}`,
  )
  // Keep the ref in sync so handleSendResult can read the current count
  // without depending on transcriptMessages in its callback deps.
  transcriptMsgCountRef.current = transcriptMessages.length

  // The most-recent `_te_model` column in the loaded transcript — the
  // default for the per-session model dropdown.
  const lastTranscriptModel = useMemo(() => {
    for (let i = entries.length - 1; i >= 0; i--) {
      const m = entries[i]!.model
      if (m) return m
    }
    return null
  }, [entries])

  // Distinct `_te_model` values seen in the loaded transcript, newest first.
  const transcriptModels = useMemo(() => {
    const seen: string[] = []
    for (let i = entries.length - 1; i >= 0; i--) {
      const m = entries[i]!.model
      if (m && !seen.includes(m)) seen.push(m)
    }
    return seen
  }, [entries])

  // Is the focused session currently processing a request? Sourced from the
  // live activity stream. Drives the chat-area thinking indicator + sidebar
  // spinner.
  // The spinner shows when the agent is actively thinking (not blocked on
  // a pending approval). `sending` is true for the entire POST /send
  // round-trip (including confirmation prompts); `pendingQuestions` is
  // non-empty when the agent is blocked waiting for approval. So the
  // spinner shows when sending AND no pending questions, or when the
  // session activity stream reports 'thinking' (e.g. a harness turn).
  const sessionIsThinking = currentSessionId !== null
    && (sessionActivity?.[currentSessionId]?.harness === 'thinking'
        || (sending && pendingQuestions.length === 0))

  // Refresh the server-derived session list when a turn COMPLETES, so values
  // the client can't compute itself stay current — notably `tokensUsed`, which
  // is derived server-side from the whole transcript. The turn may have been
  // started from any channel (web, Telegram, cron, ...), so this cannot rely on
  // the web send path's own broadcast. Keying on the existing thinking→idle
  // transition reuses a signal the transcript view already depends on, rather
  // than adding a second activity subscription.
  const wasThinkingRef = useRef(false)
  useEffect(() => {
    const nowThinking = sessionIsThinking
    if (wasThinkingRef.current && !nowThinking && currentSessionId !== null) {
      refreshLists()
    }
    wasThinkingRef.current = nowThinking
  }, [sessionIsThinking, currentSessionId, refreshLists])

  // The tool currently being executed (if any). Broadcast by the backend
  // as a `tool-call` activity event before each tool dispatch. Shown in the
  // thinking indicator so the user can see what the agent is doing during
  // long-running tool calls (e.g. SHELL_EXEC running `make lint`).
  const activeToolCall = currentSessionId !== null
    ? sessionActivity?.[currentSessionId]?.toolCall ?? null
    : null
  // Short label for the thinking indicator: "SHELL_EXEC: make lint" (the
  // most relevant arg extracted from the JSON input, not the raw JSON).
  const toolCallLabel = activeToolCall
    ? (() => {
        let detail = activeToolCall.input
        try {
          const parsed = JSON.parse(activeToolCall.input) as Record<string, unknown>
          for (const k of ['command', 'cmd', 'shell_command', 'script', 'code', 'file_path', 'path', 'pattern', 'query', 'url']) {
            const v = parsed[k]
            if (typeof v === 'string' && v.length > 0) { detail = v; break }
          }
        } catch { /* not JSON — use raw input */ }
        const trimmed = detail.length > 100 ? detail.slice(0, 100) + '…' : detail
        return `${activeToolCall.tool}: ${trimmed}`
      })()
    : null

  // Model id to display on the thinking indicator. Prefer the explicit
  // pending-thinking model captured at send-time; fall back to the most
  // recent assistant message's agentName; finally "Assistant".
  const thinkingAgentName = (() => {
    if (pendingMessageModel) return pendingMessageModel
    for (let i = transcriptMessages.length - 1; i >= 0; i--) {
      const m = transcriptMessages[i]!
      if (m.agentName && m.agentName !== 'You' && m.agentName !== 'Assistant') {
        return m.agentName
      }
    }
    return rawSessions.find((s) => s.id === currentSessionId)?.model ?? 'Assistant'
  })()

  const messages = useMemo(() => {
    // ── Diagnostic: log messages memo recomputation ──
    detectLoop('App.messages useMemo', 200, 15)
    const now = new Date().toISOString().replace('T', ' ').slice(0, 19) + 'Z'
    // Transient slash-command output rows. Each bubble carries the
    // transcript-messages count at the time the command response arrived
    // (`insertAt`). Bubbles are spliced into the transcript message list at
    // that position so they stay where the command appeared in the
    // conversation flow — no reordering when new entries arrive later.
    const sortedBubbles = [...slashBubbles].sort((a, b) => a.at - b.at)
    // Splice each slash bubble into the transcript messages at its captured
    // insert position. Bubbles are sorted by send seq, so when multiple
    // bubbles share the same insertAt they appear in send order. The splice
    // offset accumulates because each inserted bubble shifts subsequent
    // positions by 1. insertAt values beyond the current transcript length
    // (e.g. the transcript shrank due to session switch race) clamp to the
    // end so the bubble is always visible.
    const merged: Message[] = [...transcriptMessages]
    let offset = 0
    for (const sb of sortedBubbles) {
      const idx = Math.min(sb.insertAt + offset, merged.length)
      merged.splice(idx, 0, {
        id: sb.id,
        agentName: sb.title,
        agentStatus: 'idle' as const,
        timestamp: now,
        blocks: [{ id: sb.id + '-text', text: sb.text }],
        slashBubble: true,
        slashBubbleLabel: sb.label,
      })
      offset++
    }

    if (pendingMessage) {
      return [
        ...merged,
        {
          id: 'pending-user',
          agentName: 'You',
          agentStatus: 'completed' as const,
          timestamp: now,
          blocks: [{ text: pendingMessage }],
        },
        {
          id: 'pending-thinking',
          agentName: thinkingAgentName,
          agentStatus: 'thinking' as const,
          timestamp: now,
          blocks: toolCallLabel ? [{ text: toolCallLabel }] : [],
          isGenerating: true,
        },
      ]
    }
    if (sessionIsThinking) {
      return [
        ...merged,
        {
          id: 'remote-thinking',
          agentName: thinkingAgentName,
          agentStatus: 'thinking' as const,
          timestamp: now,
          blocks: toolCallLabel ? [{ text: toolCallLabel }] : [],
          isGenerating: true,
        },
      ]
    }
    return merged
  }, [transcriptMessages, pendingMessage, sessionIsThinking, thinkingAgentName, slashBubbles, toolCallLabel])

  // Clear the optimistic pending pair once the transcript gains new entries.
  useEffect(() => {
    if (pendingMessage && entries.length > entryCountAtSend.current) {
      setPendingMessage(null)
      setPendingMessageModel(null)
    }
  }, [entries.length, pendingMessage])

  const handleSend = useCallback(async (message: string) => {
    if (!currentSessionId) return
    // NOTE: there used to be an "unarchive on send" block here. It is gone on
    // purpose (requirements amendment A1): a send brings a session into Active
    // Tabs by giving it a tab, and leaves its stored status ALONE. The old
    // block issued a PUT /archived false, i.e. it rewrote the status, so an
    // Archived session came back as Recent and landed in Recent on tab close
    // instead of returning to Archived. Sendability never depended on the
    // marker — readSessionMeta never consults it.
    entryCountAtSend.current = entries.length
    // Capture the model so the pending-thinking block labels itself.
    const sessionModel = sessions.find((s) => s.id === currentSessionId)?.model
      ?? archivedSessions.find((s) => s.id === currentSessionId)?.model
      ?? null
    setPendingMessageModel(sessionModel)
    setPendingMessage(message)
    // Optimistically fill the session's first-message-snippet so the tab
    // label updates immediately (before the backend's next `lists` frame).
    // Only set the override when the session doesn't already have a
    // firstMessageSnippet AND no override is already recorded. Uses the
    // ref (not state) so the check is always against the current map —
    // no stale-closure race between the first and second send.
    const existingSession = sessions.find((s) => s.id === currentSessionId)
      ?? archivedSessions.find((s) => s.id === currentSessionId)
      ?? tabSessions.find((s) => s.id === currentSessionId)
    if (!existingSession?.firstMessageSnippet && !snippetOverridesRef.current.has(currentSessionId)) {
      const snippet = message.length > 80 ? message.slice(0, 80) + '…' : message
      snippetOverridesRef.current.set(currentSessionId, snippet)
      console.log('[snippet] set override', { sid: currentSessionId, snippet, existingSnippet: existingSession?.firstMessageSnippet ?? null, refHas: snippetOverridesRef.current.has(currentSessionId) })
      forceSnippetRerender((n) => n + 1)
    } else {
      console.log('[snippet] NOT setting override', { sid: currentSessionId, existingSnippet: existingSession?.firstMessageSnippet ?? null, refHas: snippetOverridesRef.current.has(currentSessionId) })
    }
    const seq = ++seqRef.current
    const r = await send(message, modelOverride ?? lastTranscriptModel)
    handleSendResult(r, seq)
  }, [send, entries.length, currentSessionId, archivedSessions, sessions, tabSessions, modelOverride, lastTranscriptModel, handleSendResult])

  /** Stop the current session's in-flight turn. POSTs to the backend's
   *  /api/sessions/:id/stop endpoint (sets the abort flag), then
   *  optimistically clears the `sending` flag and the pending message so
   *  the UI reverts to idle immediately. The backend's next harness-status
   *  event will confirm the idle state via the activity stream. */
  const handleStop = useCallback(() => {
    if (!currentSessionId) return
    resetSending()
    setPendingMessage(null)
    setPendingMessageModel(null)
    void stopSession(currentSessionId)
  }, [currentSessionId, resetSending])

  // ── Selection handlers ────────────────────────────────────────────────
  const handleSelectTab = useCallback((index: number) => {
    const id = `tab:${index}`
    setSelectedId(id)
    syncPath(id)
  }, [syncPath])

  /** Select a session row.
   *
   *  If the session has no open tab, this also OPENS one — which is what makes
   *  the parking statuses usable: Backlog and Icebox hold sessions out of
   *  Active Tabs, so "click it to work on it again" has to actually bring it
   *  back rather than merely rendering its transcript beside a sidebar that
   *  still shows it parked. The stored status is untouched, so closing that tab
   *  re-parks the session where it was.
   *
   *  Uses the existing `resume` tab kind, so no new endpoint and no new concept:
   *  it is the same call a "reopen this session" action would make. */
  const handleSelectSession = useCallback((id: string) => {
    const newId = `session:${id}`
    setSelectedId(newId)
    syncPath(newId)
    if (!tabs.some((t) => t.session_id === id)) {
      void createTab({ kind: 'resume', session_id: id })
    }
  }, [syncPath, tabs])

  // ── New tab / branch ──────────────────────────────────────────────────
  const handleNewTab = useCallback(() => {
    setSelectedId(null)
    setNewTabFocusTick((n) => n + 1)
    syncPath(null)
    setCustomPromptFile(null)
    branchModeRef.current = false
    setBranchParentSid(undefined)
    setBranchConvLen(undefined)
    setComposerOpen(true)
  }, [syncPath])

  // The parent session id is supplied HERE (App knows it); the ChatArea row
  // only knows the row it rendered, so it reports the conversation anchor.
  const handleBranch = useCallback((convLen: number) => {
    if (!currentSessionId) return
    branchModeRef.current = true
    // The branch's workdir starts EMPTY and nothing is inherited, so clear
    // the repo box: NewTabComposer dispatches SETUP_REPO for any non-empty
    // repo, and a leftover value would clone into the fresh workdir.
    composerSpec.setRepo('')
    composerSpec.setRepoBranch('')
    setBranchParentSid(currentSessionId)
    setBranchConvLen(convLen)
    setComposerOpen(true)
    setSelectedId(null)
    setNewTabFocusTick((n) => n + 1)
    syncPath(null)
    setCustomPromptFile(null)
  }, [syncPath, currentSessionId])

  // The NewTabComposer owns the createTab/adoptWindow call; App navigates to
  // the newly-created tab on success (so the chat input wires up to the new
  // session) and closes the composer. The WS `lists` broadcast populates the
  // sidebar with the new tab. For the attach kind, `res` is null (no
  // createTab response) — the composer just closes and the user lands back
  // on the previous selection.
  const handleComposerSubmit = useCallback((res: NewTabResponse | null) => {
    setComposerOpen(false)
    branchModeRef.current = false
    setBranchParentSid(undefined)
    setBranchConvLen(undefined)
    if (res) {
      // Prefer the session id when present — `session:<id>` resolves
      // `currentSessionId` directly without waiting for the tabs list to
      // refresh, so the chat input wires up immediately. Fall back to the
      // tab index for shell-like tabs that carry no session.
      const id = res.session_id ? `session:${res.session_id}` : `tab:${res.tab_index}`
      setSelectedId(id)
      syncPath(id)
      // Bind the configured default agent (if any) to the freshly-created
      // session so the SessionSetup screen's default dropdown selection
      // actually takes effect. The composer no longer sends body.agent, so
      // without this the session would start unbound and the agent's
      // system prompt would never be injected on the first turn. The
      // user can still override via the SessionSetup dropdown.
      //
      // When a repo URL was entered, the repo's .agents/agents.md (if any)
      // should be the default — skip the auto-bind so the SessionSetup
      // dropdown's pre-selection (the repo agents-md, which arrives after
      // the async SETUP_REPO clone) takes over. The onAgentDefsChanged
      // re-fetch + the default-resolution effect handle the re-selection.
      if (res.session_id) {
        const sid = res.session_id
        const repoUrl = composerSpec.repo.trim()
        if (repoUrl) {
          // Repo session: defer to the SessionSetup dropdown's pre-selection
          // (the repo agents-md, which arrives after SETUP_REPO). The
          // default-resolution effect picks it up when the
          // onAgentDefsChanged broadcast fires.
          void setSessionAgent(sid, null)
        } else {
          // No repo: consult GET /api/agents/default directly so a
          // just-changed default is honored even when the polled `agents`
          // list still carries the stale isDefault flag.
          void (async () => {
            const defId = await fetchDefaultAgent()
            if (defId) void setSessionAgent(sid, defId)
          })()
        }
      }
    }
  }, [syncPath])

  const handleComposerCancel = useCallback(() => {
    setComposerOpen(false)
    branchModeRef.current = false
    setBranchParentSid(undefined)
    setBranchConvLen(undefined)
  }, [])

  // ── Tab/session mutators ──────────────────────────────────────────────
  /** Set a session's parking status. Optimistic and drop-on-confirm: the
   *  override moves the row immediately, and is retired once the server
   *  reports the session at the new status (see the `statusOverrides` effect). */
  const handleSetSessionStatus = useCallback(async (id: string, status: SessionStatus) => {
    setStatusOverrides((m) => { const n = new Map(m); n.set(id, status); return n })
    // Archiving also strips the session from the Recent list immediately, so
    // the row does not linger there for a frame before the server's snapshot
    // moves it into the Archived group.
    if (status === 'archived') {
      setArchivedOptimistically((s) => { const n = new Set(s); n.add(id); return n })
    } else {
      setArchivedOptimistically((s) => { const n = new Set(s); n.delete(id); return n })
    }
    const ok = await setSessionStatus(id, status)
    if (!ok) {
      setStatusOverrides((m) => { const n = new Map(m); n.delete(id); return n })
      setArchivedOptimistically((s) => { const n = new Set(s); n.delete(id); return n })
    }
  }, [])

  const handleSetDescription = useCallback(async (id: string, description: string) => {
    const trimmed = description.trim()
    setDescriptionOverrides((m) => { const n = new Map(m); n.set(id, trimmed); return n })
    const ok = await setSessionDescription(id, trimmed.length > 0 ? trimmed : null)
    if (!ok) {
      setDescriptionOverrides((m) => { const n = new Map(m); n.delete(id); return n })
    }
  }, [])

  const handleCloseTab = useCallback(async (index: number) => {
    await closeTab(index)
    // The re-selection effect (pinnedSessionIdRef) recovers the focused
    // session after the backend compacts: either re-selects the same session
    // at its new tab index, or falls back to `session:<id>`. Do NOT clear the
    // selection here — that would blank the transcript before recovery.
  }, [])

  const handleDismissTab = useCallback(async (index: number) => {
    await dismissTab(index)
    if (selectedId === `tab:${index}`) {
      setSelectedId(null)
      syncPath(null)
    }
  }, [selectedId, syncPath])

  const handleAcknowledgeTab = useCallback(async (index: number) => {
    await acknowledgeTab(index)
  }, [])

  const handleReleaseTab = useCallback(async (index: number) => {
    await releaseHarness(index)
    if (selectedId === `tab:${index}`) {
      setSelectedId(null)
      syncPath(null)
    }
  }, [selectedId, syncPath])

  const handleDestroyHarness = useCallback(async (index: number, confirmAdopted: boolean) => {
    await destroyHarness(index, confirmAdopted)
    if (selectedId === `tab:${index}`) {
      setSelectedId(null)
      syncPath(null)
    }
  }, [selectedId, syncPath])

  // ── Derived view state ────────────────────────────────────────────────
  const selectedHarnessTab = useMemo(() => {
    if (!selectedId?.startsWith('tab:')) return null
    const idx = parseInt(selectedId.slice('tab:'.length), 10)
    const t = tabs.find((tab) => tab.index === idx)
    return t && t.kind === 'harness' ? t : null
  }, [selectedId, tabs])

  const displayAgent = selectedId
    ? deriveAgent(selectedId, tabs, sessions, archivedSessions, tabSessions)
    : null

  const selectedSession = useMemo(() => {
    const base = sessions.find((s) => s.id === currentSessionId)
      ?? archivedSessions.find((s) => s.id === currentSessionId)
      ?? tabSessions.find((s) => s.id === currentSessionId)
      ?? null
    if (!base) return null
    const override = descriptionOverrides.get(base.id)
    return override === undefined
      ? base
      : { ...base, description: override.length > 0 ? override : null }
  }, [sessions, archivedSessions, tabSessions, currentSessionId, descriptionOverrides])

  // Sync the front-matter toggle from the focused session's persisted
  // value. A session that predates the toggle (or whose field the server
  // omits) reports the default: front matter ON.
  useEffect(() => {
    if (!selectedSession) return
    const override = frontMatterOverrides.get(selectedSession.id)
    if (override !== undefined) {
      // The user's choice hasn't been confirmed by the server yet.
      setSealFrontMatter(override)
      return
    }
    setSealFrontMatter(selectedSession.sealFrontMatter !== false)
  }, [selectedSession, frontMatterOverrides])

  // Drop the override once the server reports the session's persisted
  // value matches what the user chose (the toggle was applied).
  useEffect(() => {
    if (!selectedSession) return
    const override = frontMatterOverrides.get(selectedSession.id)
    if (override === undefined) return
    if (selectedSession.sealFrontMatter === override) {
      setFrontMatterOverrides((prev) => {
        if (!prev.has(selectedSession.id)) return prev
        const next = new Map(prev)
        next.delete(selectedSession.id)
        return next
      })
    }
  }, [selectedSession, frontMatterOverrides])

  // Value shown in the input-row model dropdown. For a provider session, the
  // default is the most-recent transcript `_te_model`; a user override takes
  // precedence. `null` ⇒ the dropdown is suppressed (harness sessions, a
  // model-less transcript, or compose mode).
  const modelDropdownValue: string | null = (() => {
    if (selectedSession?.runtime.startsWith('session:')) return modelOverride ?? lastTranscriptModel
    return null
  })()

  // The session's token count comes from the server (SessionInfo.tokensUsed),
  // NOT from `entries`. `entries` is the loaded chunk window, which the
  // transcript reducer replaces wholesale on scroll — deriving the count from
  // it made scrolling change the number. See sessionEntryFactsFast.
  const tokensUsed = selectedSession?.tokensUsed ?? 0

  // ── Render ────────────────────────────────────────────────────────────
  // The top-level section switches the entire body. "Sessions" is the
  // existing sessions/tabs/chat UI; "Agents" + "Skills" are the CRUD views.
  return (
    <>
      <TopBar section={section} onSectionChange={handleSectionChange} />
      {section === 'providers' ? (
        <ProvidersView />
      ) : section === 'channels' ? (
        <ChannelsView />
      ) : section === 'agents' ? (
        <AgentsView />
      ) : section === 'skills' ? (
        <SkillsView />
      ) : section === 'repos' ? (
        <ReposView />
      ) : section === 'cron' ? (
        <CronView />
      ) : section === 'machines' ? (
        <MachinesView />
      ) : section === 'secrets' ? (
        <SecretsView />
      ) : section === 'files' ? (
        <FilesView />
      ) : section === 'access' ? (
        <AccessView />
      ) : (
        <div className="flex flex-1 min-h-0">
          <Sidebar
            tabs={tabs}
            sessions={sessions}
            archivedSessions={archivedSessions}
            tabSessions={tabSessions}
            selectedId={selectedId}
            sessionActivity={sessionActivity}
            onSelectTab={handleSelectTab}
            onSelectSession={handleSelectSession}
            onNewTab={handleNewTab}
            onCloseTab={handleCloseTab}
            onSetSessionStatus={handleSetSessionStatus}
            statusSections={statusSections0}
            statusOverrides={statusOverrides}
            statusSessions={statusSessions}
            onDismissTab={handleDismissTab}
            onAcknowledgeTab={handleAcknowledgeTab}
            onReleaseTab={handleReleaseTab}
          />
          {composerOpen ? (
            <div className="flex-1 overflow-y-auto" style={{ background: 'var(--bg-base)' }}>
              <NewTabComposer
                spec={composerSpec}
                onSubmit={handleComposerSubmit}
                onCancel={handleComposerCancel}
                branchParentSid={branchParentSid}
                branchConvLen={branchConvLen}
              />
            </div>
          ) : selectedHarnessTab ? (
            <HarnessControls
              tab={selectedHarnessTab}
              session={
                sessions.find((s) => s.id === selectedHarnessTab.session_id)
                ?? archivedSessions.find((s) => s.id === selectedHarnessTab.session_id)
                ?? null
              }
              onOpenSession={handleSelectSession}
              onRelease={handleReleaseTab}
              onDestroy={handleDestroyHarness}
            />
          ) : (
            <ChatArea
              selectedAgent={displayAgent ?? DEFAULT_AGENT}
              selectedSession={selectedSession}
              streamStatus={streamStatus}
              streamError={streamError}
              streamReconnectAttempts={streamReconnectAttempts}
              onStreamReconnect={streamReconnectNow}
              onSetDescription={handleSetDescription}
              messages={messages}
              loading={loading}
             hasMore={hasMore}
             isViewingLatest={isViewingLatest}
             loadingMore={loadingMore}
             loadOlder={loadOlder}
              loadFromBeginning={loadFromBeginning}
              loadLatest={loadLatest}
              onSend={currentSessionId ? handleSend : undefined}
              sending={sending}
              onStop={sessionIsThinking ? handleStop : undefined}
             isSessionThinking={sessionIsThinking}
              tokensUsed={tokensUsed}
              sessionStart={selectedSession?.createdAt ?? null}
              agents={agents}
              currentAgent={selectedAgent}
              onAgentChange={handleAgentChange}
              customPromptFile={customPromptFile}
              onCustomPromptFile={handleCustomPromptFile}
              sealFrontMatter={sealFrontMatter}
              onSealFrontMatterChange={handleSealFrontMatterChange}
              newTabFocusTick={newTabFocusTick}
              selectedId={selectedId}
              onBranch={selectedSession?.runtime.startsWith('session:') ? handleBranch : undefined}
              currentModel={modelDropdownValue}
              availableModels={[...transcriptModels]}
              onModelChange={modelDropdownValue !== null ? setModelOverride : undefined}
              pendingQuestions={pendingQuestions}
              onAnswerQuestion={(qid, ans) => {
                if (currentSessionId) void answerQuestion(currentSessionId, qid, ans)
              }}
              onAnswerQuestionText={(qid, answer) => {
                if (currentSessionId) return answerQuestionText(currentSessionId, qid, answer)
                return Promise.resolve(false)
              }}
              onCancelQuestion={(qid) => {
                if (currentSessionId) void cancelQuestion(currentSessionId, qid)
              }}
            />
          )}
        </div>
      )}
      <PerfOverlay />
    </>
  )
}
