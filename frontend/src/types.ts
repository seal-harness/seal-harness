// Seal Harness frontend types — rebuilt against the Seal gateway's wire
// shapes (the widened REST surface from T10/T11 + the StreamBroker events
// from T2). Field names match the gateway's JSON exactly; the UI-internal
// derivation types (Message/MessageContent) are structural mirrors of the
// reference layout.

// ── Agent ──────────────────────────────────────────────────────────────

export type AgentStatus = 'needs-input' | 'thinking' | 'idle' | 'completed'

export interface Agent {
  id: string
  name: string
  status: AgentStatus
  tokenCount: string
  description?: string
}

// ── Harness ────────────────────────────────────────────────────────────

/** Liveness of a harness, as the gateway reports it. Maps the backend's
 *  `Liveness` (`Idle`/`Thinking`/`AwaitingInput`/`Exited`/`Orphaned`) to
 *  the UI-facing vocabulary. */
export type HarnessActivity = 'thinking' | 'idle' | 'needs-input' | 'stopped'

export interface HarnessInfo {
  name: string
  activity: HarnessActivity
}

// ── Session ────────────────────────────────────────────────────────────

/** A session's PARKING status — the operator's intent for it, not its
 *  liveness. Distinct from `TabInfo.status`, which is harness liveness
 *  (`running | idle | exited | orphaned`). The names are similar on purpose
 *  (both are statuses of a session-ish thing) but the vocabularies do not
 *  overlap, which is why the wire key is `sessionStatus`, not `status`.
 *
 *  `active` is NOT a member: it is derived from whether a session has an open
 *  tab, so it is never stored and never settable. */
export type SessionStatus =
  | 'recent'
  | 'backlog'
  | 'icebox'
  | 'finished'
  | 'canceled'
  | 'archived'

/** Every status the user can CHOOSE, in the order the menu renders them.
 *
 *  `recent` is deliberately absent: it is the default "no decision yet" value,
 *  not a choice. Recent Sessions is the union of finished + canceled (+
 *  undecided), and a decided session stays there carrying its own icon — so a
 *  "Recent" menu item would have nothing to mean. */
export const SETTABLE_STATUSES: SessionStatus[] = [
  'backlog',
  'icebox',
  'finished',
  'canceled',
  'archived',
]

/** Whether a session in this status is listed in Recent Sessions: the
 *  undecided default plus the two decided end states. */
export function isRecentListStatus(s: SessionStatus | undefined): boolean {
  return s === undefined || s === 'recent' || s === 'finished' || s === 'canceled'
}

/** The user-facing label for a parking status. Named `sessionStatusLabel`
 *  rather than `statusLabel`: there are already two module-scoped
 *  `statusLabel` maps meaning LIVENESS (`ActiveTabs.tsx`, `HarnessControls.tsx`),
 *  and picking the wrong import would silently render "running" as a parking
 *  status. */
export const sessionStatusLabel: Record<SessionStatus, string> = {
  recent: 'Recent',
  backlog: 'Backlog',
  icebox: 'Icebox',
  finished: 'Finished',
  canceled: 'Canceled',
  archived: 'Archived',
}

/** A session row from `GET /api/sessions` / `GET /api/sessions/archived`.
 *  Matches the gateway's `SessionInfo` JSON (the widened `SessionMeta` +
 *  channel provenance from `MessageSource`). */
export interface SessionInfo {
  id: string
  /** The agent definition bound to this session at init (from `default_agent`
   *  in `config.toml`), or null. */
  agent: string | null
  /** `"session:<provider>"` — the runtime kind + provider label. */
  runtime: string
  model: string
  /** The URL of the repo cloned into the session's workdir via SETUP_REPO,
   *  or null when no repo has been cloned. */
  repoUrl: string | null
  lastActive: string
  createdAt: string
  description: string | null
  autoSummary: string | null
  firstMessageSnippet: string | null
  /** Communications channel name of the session origin (e.g. "signal",
   *  "telegram", "cli"), or null when no source was recorded. */
  channel: string | null
  /** The execution machine this session runs on. Always present: a session
   *  that recorded none reports the machine it resolves to (the configured
   *  default, else the implicit `local`), never null — so the sidebar never
   *  has a blank column and consumers never branch. */
  machine: string
  /** Channel user id of the session origin, or null when the channel
   *  carries no user id (e.g. `seal tui` → the `cli` channel). */
  channelUserId: string | null
  /** ISO timestamp of the most recent user (request-direction) message in
   *  the session's transcript, or null when the session has no transcript
   *  or no user message. Used by the sidebar to sort the Active Tabs list
   *  (newest last-user-message first within each status bucket). */
  lastUserMessageAt: string | null
  /** The session's parking status. Optional so the SPA still works against an
   *  older server that omits the field; `undefined` means "unknown", which the
   *  status menu renders as nothing selected rather than as `recent` — a row
   *  must not claim a fact the server never stated. */
  sessionStatus?: SessionStatus
  /** Context occupancy of the most recent completed response (the provider's
   *  reported `input + output` tokens), derived server-side from the whole
   *  session's `entries.jsonl`. Null when no response has reported usage.
   *  Optional so the SPA still works against an older server that omits the
   *  field; `undefined` reads as "unknown" (rendered as 0). */
  tokensUsed?: number | null
  /** Whether the harness injects its own front matter (static guidance
   *  blocks, the auto-loaded `seal-usage` skill, the codegraph skill, and
   *  the available-skills / available-agents catalogs) into the session's
   *  system prompt. True (the default) injects it; false means the system
   *  prompt is the selected agent's prompt and nothing else. Optional so
   *  the SPA still works against an older server that omits the field;
   *  `undefined` is read as the default (front matter ON). */
  sealFrontMatter?: boolean
}

/** Cascade used to pick the display title for a session.
 *  Order: user-set description → model-generated summary → snippet of
 *  the first user message → agent name → short id prefix. */
export function sessionDisplayTitle(s: SessionInfo): string {
  if (s.description)         return s.description
  if (s.autoSummary)         return s.autoSummary
  if (s.firstMessageSnippet) return s.firstMessageSnippet
  if (s.agent)               return s.agent
  return s.id.slice(0, 12) || 'New session'
}

/** Strip the Anthropic date suffix and verbose family prefix from a
 *  model id so we can fit it in tight UI surfaces. Examples:
 *    claude-sonnet-4-20250514 → sonnet-4
 *    other ids pass through unchanged. */
export function shortenModel(model: string): string {
  const m = model.match(/claude-(\w+-\d+)/)
  return m ? m[1]! : model
}

/** Derive a short display name from a repo URL by taking the last path
 *  component and stripping a trailing @.git@. Examples:
 *    https://github.com/seal-harness/seal-harness.git → seal-harness
 *    git@github.com:foo/bar-baz                       → bar-baz
 *    https://gitlab.com/group/proj                    → proj
 *  Returns an empty string for an empty/whitespace URL. */
export function repoNameFromUrl(url: string | null | undefined): string {
  if (!url) return ''
  const trimmed = url.trim()
  if (!trimmed) return ''
  // Strip trailing .git and trailing slash
  let path = trimmed.replace(/\.git$/, '').replace(/\/$/, '')
  // Handle git@host:path format — take the part after ':'
  const colonIdx = path.indexOf(':')
  if (path.startsWith('git@') && colonIdx >= 0) {
    path = path.slice(colonIdx + 1)
  }
  // Handle scheme://host/path — take the path part
  const schemeIdx = path.indexOf('://')
  if (schemeIdx >= 0) {
    path = path.slice(schemeIdx + 3)
    // Drop the host
    const slashIdx = path.indexOf('/')
    if (slashIdx >= 0) path = path.slice(slashIdx + 1)
    else return ''
  }
  // Take the last path component
  const parts = path.split('/').filter(Boolean)
  return parts[parts.length - 1] ?? ''
}

/** Extract the provider label from the @runtime@ field
 *  (@"session:<provider>"@ → @<provider>@). Returns an empty string when
 *  the runtime doesn't match the expected shape. */
export function providerFromRuntime(runtime: string | null | undefined): string {
  if (!runtime) return ''
  const prefix = 'session:'
  return runtime.startsWith(prefix) ? runtime.slice(prefix.length) : ''
}

/** Agent + communications channel formatted as "agent · channel:userId"
 *  (with the middle dot). The model is deliberately omitted — it can change
 *  over a session's lifetime. The channel piece is shown only when the
 *  origin carries a channel user id; sessions with no channel user id
 *  (e.g. `seal tui` — the `cli` channel) show just the agent. Skips either
 *  piece if missing. */
export function sessionSubtitle(s: { agent?: string | null; channel?: string | null; channelUserId?: string | null }): string {
  const parts: string[] = []
  if (s.agent) parts.push(s.agent)
  if (s.channelUserId) parts.push(`${s.channel ?? ''}:${s.channelUserId}`)
  return parts.join(' · ')
}

// ── Tab ─────────────────────────────────────────────────────────────────

/** Liveness of a tab/harness. `exited` (harness process died, window still
 *  present) and `orphaned` (no live window for this id) replace the old
 *  collapsed `crashed` value — the backend now reports them distinctly. */
export type TabStatus = 'running' | 'idle' | 'exited' | 'orphaned'

/** Where a harness entered the registry, surfaced as a small pill. */
export type TabOrigin = 'spawned' | 'discovered' | 'adopted'

export interface TabInfo {
  index: number
  kind: string
  /** Harness-only fallback label (the tmux window/session name), or null for
   *  session-backed tabs. The tab's DISPLAY label is NOT this field — it is
   *  derived from the backing session's title (see `tabDisplayLabel`), so a
   *  session-backed tab reads identically to its Recent Sessions row. This
   *  `label` is only the last-resort fallback for harness tabs whose session
   *  has not (yet) resolved. */
  label: string | null
  status: TabStatus
  session_id: string | null
  /** The harness window's name/session changed out-of-band since Seal last
   *  reconciled it. An orthogonal flag (not a liveness state) — shows a
   *  ⚠ "edited" pill + an Acknowledge action. */
  extModified?: boolean
  /** The last reconcile sweep failed for this entry, so its liveness is held
   *  from the previous tick. Renders a subtle dimmed cue, no distinct glyph. */
  stale?: boolean
  /** How the harness entered the registry. */
  origin?: TabOrigin
  /** A copyable `tmux attach -t …` command for live rows, or null when the
   *  tab has no attachable window. */
  attachCommand?: string | null
}

/** Resolve the display label for a tab. The label is the backing SESSION's
 *  title (so a tab reads identically to its Recent Sessions row); only when no
 *  session resolves do we fall back to the harness `label`, and as an absolute
 *  last resort an ellipsis — NEVER blank. Centralized so every tab-label
 *  consumer (sidebar rows, harness header, chat-header title) agrees. */
export function tabDisplayLabel(tab: TabInfo, session: SessionInfo | null | undefined): string {
  if (session) return sessionDisplayTitle(session)
  return tab.label ?? '…'
}

/** Find the session backing a tab id across the live (recents), archived, and
 *  active-tab lists. `tabSessions` carries the SessionInfo for sessions that
 *  back an open tab — the backend's `partitionSessions` (Seal.Tabs.Partition)
 *  dedups these OUT of recents/archived so the three lists are mutually
 *  exclusive by construction, and the tab snapshot is meta-free, so without
 *  consulting `tabSessions` an OPEN tab's session would resolve nowhere (no
 *  chat-header pencil, stale title). Returns undefined when the id is
 *  null/unknown. */
export function findSession(
  id: string | null | undefined,
  sessions: SessionInfo[],
  archivedSessions: SessionInfo[],
  tabSessions: SessionInfo[] = [],
  statusSessions: SessionInfo[] = [],
): SessionInfo | undefined {
  if (!id) return undefined
  return sessions.find((s) => s.id === id)
    ?? archivedSessions.find((s) => s.id === id)
    ?? tabSessions.find((s) => s.id === id)
    ?? statusSessions.find((s) => s.id === id)
}

/** Convert a numeric tab index (0..35) to its single-character display label,
 *  mirroring the backend's `tabIndexToChar` (0→'0', 9→'9', 10→'a', 35→'z').
 *  This keeps the web frontend's tab badges in sync with the `/tab list` CLI
 *  and the chat-channel routing grammar, which all use this single-char
 *  scheme. Indices outside 0..35 are returned as their decimal string (they
 *  should never occur from the backend, but we fail soft rather than crash). */
export function tabIndexToChar(index: number): string {
  if (index >= 0 && index <= 9) return String(index)
  if (index >= 10 && index <= 35) return String.fromCharCode('a'.charCodeAt(0) + index - 10)
  return String(index)
}

// ── Discovery (harness adoption) ───────────────────────────────────────

/** An external (unmanaged) tmux window that Seal discovered via an on-demand
 *  discovery scan and could be adopted. Transient, metadata-only — it is NOT
 *  a registry entry and carries no capture capability. Mirrors the backend
 *  `DiscoverableWindow` JSON (snake_case `window_name`/`window_index`/
 *  `pane_pid`), mapped to camelCase at the fetch boundary. */
export interface DiscoverableWindow {
  session: string
  windowName: string
  windowIndex: number
  /** The pane's shell PID, or null when tmux reported none. */
  panePid: number | null
}

// ── Agent defs + Providers (gateway lookups) ───────────────────────────

export interface AgentInfo {
  name: string
  isDefault: boolean
  /** The human-readable display name (from the def's frontmatter `name`, or
   *  a friendly fallback like "Project (agents.md)" for the repo-level
   *  `agents-md` def). The dropdown renders this when present, falling back
   *  to `name` (the id). Backend: `agentInfoJson` `displayName` field. */
  displayName?: string
}

export interface ProviderInfo {
  name: string
  /** Ollama's observed readiness. **Absent** (not null) for every other
   *  provider and for custom OpenAI-compatible instances. */
  readiness?: ProviderReadiness
  /** The usable-model count that accompanies `readiness: 'ready'`. Absent
   *  otherwise. Lowercase snake_case: this endpoint keeps its own casing. */
  readiness_models?: number
  /** True for the provider Seal is configured to use (from CLI flag or
   *  config file). At most one entry has it set to true. */
  isDefault?: boolean
  /** The configured default model for this provider, if any. */
  defaultModel?: string
  /** Operator-configured frequently-used models for this provider. Offered
   *  as suggestions by the new-tab model combobox. Absent means none. */
  models?: string[]
  /** Whether this provider has a usable credential (or is keyless, like
   *  local Ollama). The backend's /api/providers sets this for every entry;
   *  absent is treated as configured (back-compat with older test mocks). */
  configured?: boolean
}

// ── Provider CRUD (detailed) ───────────────────────────────────────────

/** Ollama's observed readiness (design §D3). One enum, no free text: the
 *  backend never sends RAM bytes, model names or sizes. */
export type ProviderReadiness =
  | 'pending'
  | 'unknown'
  | 'not-installed'
  | 'not-running'
  | 'no-models'
  | 'no-fitting-model'
  | 'ready'
  | 'cloud'

/** The auth status of a provider, as reported by GET /api/providers/all.
 *  Mirrors the backend's authStatus field. */
export type ProviderAuthStatus = 'api-key' | 'oauth' | 'keyless' | 'none' | 'vault-locked'

/** The detailed provider info returned by GET /api/providers/all, showing
 *  ALL known providers (configured + unconfigured) with their auth status,
 *  config fields, and whether the provider is the default. */
export interface ProviderDetail {
  name: string
  /** Ollama's observed readiness. Absent for every other provider. */
  readiness?: ProviderReadiness
  /** The usable-model count for `readiness: 'ready'`. camelCase here: this
   *  endpoint is a 1:1 wire mapping like `authStatus`/`isDefault`. */
  readinessModels?: number
  /** The provider implementation ("anthropic", "ollama", "ollama-cloud",
   *  "openrouter", "openai", "openai-compatible"). For a custom
   *  OpenAI-compatible instance `name` is the operator-chosen unique name and
   *  `type` is "openai-compatible". */
  type?: string
  isDefault: boolean
  defaultModel: string | null
  /** Operator-configured frequently-used models for this provider. */
  models: string[]
  baseUrl: string | null
  authStatus: ProviderAuthStatus
  /** Whether the operator must SUPPLY a base URL / unique name. This is a
   *  validation question, NOT a visibility one: Ollama's base URL is optional
   *  yet must still be shown, because it is the only GUI path to a remote
   *  daemon (design D7). */
  requiresBaseUrl: boolean
  requiresName: boolean
}

/** The body for POST /api/providers and PUT /api/providers/:name. The
 *  api_key is write-only — never returned by the API. `type` is required when
 *  creating a custom OpenAI-compatible instance (name is its unique id). */
export interface ProviderInput {
  name?: string
  type?: string
  api_key?: string
  base_url?: string
  default_model?: string
  /** Frequently-used models for this provider. Sent as an array; a blank
   *  entry is ignored by the backend. Pass [] to clear the list. */
  models?: string[]
}

// ── Channel CRUD ───────────────────────────────────────────────────────

/** The auth status of a channel, as reported by GET /api/channels.
 *  Mirrors the backend's authStatus field. */
export type ChannelAuthStatus = 'configured' | 'missing-credential' | 'vault-locked'

/** The detailed channel info returned by GET /api/channels, showing ALL
 *  configured channels. camelCase response wire keys match the backend's
 *  JSON 1:1 (no mapping function needed, like ProviderDetail). */
export interface ChannelDetail {
  id: string
  kind: string
  label: string | null
  account: string | null
  textChunkLimit: number | null
  allowFrom: string[] | null
  authStatus: ChannelAuthStatus
}

/** The body for POST /api/channels. Wire keys are snake_case, matching the
 *  request body 1:1 (like ProviderInput). `token` is write-only — never
 *  returned by the API. */
export interface ChannelInput {
  id: string
  kind: string
  label?: string
  account?: string
  token?: string
  text_chunk_limit?: number
  allow_from?: string[]
}

/** The body for PUT /api/channels/:id. All optional — only provided fields
 *  are updated. `kind` and `id` are immutable. */
export interface ChannelUpdateInput {
  label?: string
  account?: string
  token?: string
  text_chunk_limit?: number
  allow_from?: string[]
}

/** The outcome of a channel create/update mutation. On success `channel`
 *  carries the updated detail; on failure `error` carries the backend's
 *  error message. The token is NEVER echoed back. */
export type ChannelMutationResult =
  | { ok: true; channel: ChannelDetail }
  | { ok: false; error: string }

// ── Agent CRUD (full def) ──────────────────────────────────────────────

/** The opcode-allow-list wire shape: the string "all" or an array of
 *  opcode-name strings. Mirrors the backend's 'AllowList OpName' JSON
 *  encoding. */
export type ToolsAllowList = 'all' | string[]

/** The full agent definition returned by GET /api/agents (now widened to
 *  include every field) and GET /api/agents/:id, and accepted by POST
 *  /api/agents + PUT /api/agents/:id. `id` and `name` are both present:
 *  `id` is the canonical AgentDefId (used to address the def), `name` is
 *  the legacy wire field that the SessionSetup dropdown echoes back as
 *  body.agent (also the AgentDefId text), and `displayName` is the
 *  human-readable name from the def's frontmatter. */
export interface AgentDefInfo {
  id: string
  name: string
  isDefault: boolean
  displayName: string
  provider: string
  model: string
  system: string | null
  tools: ToolsAllowList
  group: string | null
  created_at: string
  updated_at: string
  session: string
}

/** The body for POST /api/agents + PUT /api/agents/:id. The `id` is
 *  required for POST (the caller picks it); PUT takes the id from the
 *  path. To RENAME an existing def on PUT, send `new_id` with the new
 *  AgentDefId — the backend deletes the old id and writes the new one
 *  (provenance preserved). Provenance fields (created_at / updated_at /
 *  session) are stamped server-side and never sent by the client. */
export interface AgentDefInput {
  id?: string
  new_id?: string
  name?: string
  provider?: string
  model?: string
  system?: string | null
  tools?: ToolsAllowList
  group?: string | null
}

// ── Skill CRUD ─────────────────────────────────────────────────────────

/** The full skill returned by GET /api/skills / GET /api/skills/:id, and
 *  accepted by POST /api/skills + PUT /api/skills/:id. Mirrors the
 *  backend's 'Skill' JSON (snake_case keys match the wire). */
export interface SkillInfo {
  id: string
  description: string
  group: string | null
  body: string
  created_at: string
  updated_at: string
  session: string
}

/** The body for POST /api/skills + PUT /api/skills/:id. The `id` is
 *  required for POST; PUT takes the id from the path. To RENAME an
 *  existing skill on PUT, send `new_id` with the new SkillId. */
export interface SkillInput {
  id?: string
  new_id?: string
  group?: string | null
  description?: string
  body?: string
}

// ── Source-control repo registry ─────────────────────────────────────────

/** The credential kind for a source-control repo. */
export type RepoCredentialKind = 'pat' | 'deploy_key' | 'machine_user'

/** The credential descriptor stored in repos.toml — a vault key NAME, never
 *  a secret value. The actual credential lives in the Seal vault. */
export interface RepoCredential {
  kind: RepoCredentialKind
  vault_key: string
  username?: string   // only for machine_user
}

/** A source-control repo returned by GET /api/repos + GET /api/repos/:id, and
 *  accepted by POST /api/repos + PUT /api/repos/:id. Mirrors the backend
 *  SourceRepo JSON (snake_case wire). No secret-value field ever appears. */
export interface RepoInfo {
  id: string
  url: string
  vcs_kind: 'git' | 'github'
  credential: RepoCredential
  /** The deploy-key public key (present iff credential.kind == deploy_key
   *  and the key was generated). Public data — safe to display. */
  deploy_key_public?: string
  /** The path to the encrypted keyfile on the harness disk (ciphertext).
   *  Present iff credential.kind == deploy_key + key was generated. */
  keyfile_path?: string
}

/** The body for POST /api/repos + PUT /api/repos/:id. The id is required for
 *  POST; PUT takes the id from the path. No new_id (ids are stable). */
export interface RepoInput {
  id?: string
  url: string
  vcs_kind: 'git' | 'github'
  credential: RepoCredential
  /** If true AND credential.kind == deploy_key, the server generates a new
   *  deploy keypair (ssh-keygen) + stores the encrypted keyfile + the
   *  passphrase in the vault. The response carries the public key. */
  generate_key?: boolean
  /** Write-only: the PAT (or machine-user bot token) the operator pastes in
   *  the form. Sent to the server ONLY on create or rotation (PUT with a
   *  non-empty token). On create with credential.kind pat/machine_user the
   *  server vhPut's it into the vault under credential.vault_key. NEVER
   *  persisted in repos.toml, NEVER returned by the API (RepoInfo has no
   *  token field), NEVER echoed back to the UI. Optional: when absent the
   *  server leaves the vault untouched (the out-of-band /vault add path). */
  token?: string
}

/** The response from GET /api/repos/:id/deploy-key + POST
 *  /api/repos/:id/deploy-key/generate: the public key + host-aware setup
 *  instructions. No private key ever appears. */
export interface DeployKeyInfo {
  public_key: string
  setup_instructions: string
}

/** Human-readable label for each credential kind (mirrors the backend
 *  credentialKindLabel + the /repo --cred help text). */
export const REPO_CRED_LABELS: Record<RepoCredentialKind, string> = {
  deploy_key: 'SSH Deploy Key',
  pat: 'Personal Access Token',
  machine_user: 'Bot Account',
}

// ── Vault Secret ───────────────────────────────────────────────────────

/** The body for POST /api/secrets (create/upsert) and PUT /api/secrets/:name
 *  (update). The value is write-only — never returned by the API. */
export interface SecretInput {
  name: string
  value: string
}

// ── Transcript ─────────────────────────────────────────────────────────

export interface TranscriptEntry {
  id: string
  timestamp: string
  direction: 'request' | 'response'
  /** The transcript entry's payload as a JSON object. The backend sends this
   *  as a JSON object (not a string) so the frontend can access its fields
   *  directly without a second `JSON.parse` pass. The legacy path
   *  (`teLineToFrontend`) still encodes `payload` as a JSON string for
   *  backward compatibility; the reconstructed path (`reconEntryToFrontend`)
   *  sends it as an object. `transcriptToMessages` handles both shapes via
   *  `tryParsePayload`. */
  payload: Record<string, unknown> | string
  harness: string | null
  model: string | null
  /** The conversation length AFTER this entry's messages — the branch
   *  anchor, rendered onto the derived `Message`. Null on legacy
   *  `transcript.jsonl` rows, which carry no trustworthy position. */
  convLen?: number | null
  /** The originating communications-channel label of this entry (e.g.
   *  "telegram", "web", "cli"), or null when the entry carries no channel
   *  (response entries, CLI TUI turns with no MessageSource, the
   *  conversation-only fallback path). Stamped into the request entry's
   *  erMeta by runTurn's requestMeta, and into SKILL_LOAD entries by
   *  recordSkillLoadResult. Surfaced so the frontend can attribute user
   *  messages and skill loads to the channel they came from. */
  channel: string | null
  /** The authenticated sender user id on the originating channel (a Telegram
   *  user id, or a Signal phone/uuid), or null when the channel carried no
   *  sender identity (web/CLI, response entries, the conversation-only
   *  fallback). Stamped into the request entry's erMeta as `userId` by
   *  runTurn's requestMeta. */
  userId: string | null
  /** Whether this is a harness-internal entry (e.g. the synthetic
   *  continuation prompt appended after a StopMaxTokens truncation).
   *  When true, the frontend hides the entry from the chat view so the
   *  user doesn't see system-injected messages as user bubbles. Null
   *  for entries that don't carry the internal flag (the common case:
   *  real user messages, responses, harness entries). */
  internal: boolean | null
  /** The full, verbatim on-disk transcript.jsonl line for this entry — all 9
   *  `_te_*` fields including `_te_metadata`, byte-faithful to disk. Surfaced in
   *  the "View raw JSON (message)" modal. Required, never optional, per the
   *  governing principle: Seal always makes EVERYTHING visible to the user;
   *  raw views must never silently hide fields. Empty string for the
   *  reconstructed (two-file) path — the modal falls back to `payload`. */
  raw: string
  /** Set to `true` when this entry was delivered via an `entry-update` event,
   *  indicating the entry is still being streamed and may be updated further.
   *  Absent (undefined) or false for finalized `entry` events. */
  streaming?: boolean
}

// ── File Explorer ───────────────────────────────────────────────────────

/** A single entry in a directory listing. Mirrors the backend's
 *  `FeEntry` JSON (camelCase at the fetch boundary). */
export interface FileEntry {
  name: string
  isDir: boolean
  isSymlink: boolean
  size: number | null
  mtime: string | null
}

/** The result of `GET /api/files?path=<dir>`. Mirrors the backend's
 *  `FeListing` JSON. */
export interface FileListing {
  path: string
  entries: FileEntry[]
  truncated: boolean
  warning: string | null
}

/** The result of `GET /api/files/content?path=<file>`. Mirrors the
 *  backend's `FeContent` JSON. When `isBinary` is true, `content` is a
 *  placeholder message and should NOT be rendered as file text. */
export interface FileContent {
  path: string
  content: string
  truncated: boolean
  linesRead: number
  isBinary: boolean
}

/** Image extensions the file explorer previews inline. Mirrors the backend
 *  allowlist in `Seal.Gateway.MediaType`; the two must not drift, or the
 *  viewer shows a broken image for a path the backend will not serve as an
 *  image.
 *
 *  `.svg` IS included. SVG is scriptable, but the preview renders it through
 *  an `<img>`, where browsers never execute SVG script or load its
 *  subresources. The remaining risk — the file is also reachable as a
 *  document at its own URL — is closed server-side by the hardening CSP that
 *  the backend attaches to every inline SVG response, not here. */
const INLINE_IMAGE_EXTENSIONS = [
  '.png', '.jpg', '.jpeg', '.gif', '.webp', '.avif', '.bmp', '.ico', '.svg',
] as const

/** True when `path` names a file the backend will serve as an inline image.
 *  Judged on the final extension, case-insensitively, and never when the
 *  whole filename is the suffix (a `.png` dotfile is not an image). */
export function isPreviewableImage(path: string): boolean {
  const base = path.slice(path.lastIndexOf('/') + 1)
  const dot = base.lastIndexOf('.')
  if (dot <= 0) return false
  return (INLINE_IMAGE_EXTENSIONS as readonly string[]).includes(base.slice(dot).toLowerCase())
}

/** The result of `GET /api/files/stat?path=<file>`. Mirrors the backend's
 *  `FileStat` JSON. `mtimeEpoch` is null when mtime is unavailable. */
export interface FileStat {
  path: string
  size: number
  mtimeEpoch: number | null
}

/** The result of `GET /api/files/download/manifest?path=<file>`. O(1)
 *  metadata — no hash list (per design §12). The client computes
 *  chunkCount from size/chunkSize. */
export interface FileManifest {
  path: string
  size: number
  mtimeEpoch: number | null
  chunkSize: number
  chunkCount: number
}

// ── Message derivation (UI-internal, from TranscriptEntry) ─────────────

export interface CodeSpan {
  type: 'kw' | 'str' | 'fn' | 'cm' | 'text'
  text: string
}

export interface ToolCallInfo {
  id: string                // stable id (from the provider's tool_use_id when available)
  name: string              // tool name, e.g. "shell"
  input: unknown            // argument payload
  result?: string           // matching tool_result content, pretty-printed
  resultIsError?: boolean
  exitCode?: number | null  // exit code parsed from the result, when available
}

/** A tool-definition block, shown collapsed by default. `count` and
 *  `names` drive the compact collapsed header (e.g. "3 tools: shell, read,
 *  edit"); `descriptions` carries the per-tool one-line description;
 *  `json` is the verbatim tools array the LLM was sent, rendered in a
 *  pretty-printed <pre> when expanded. Nested inside the System block
 *  as an independently collapsible sub-section. */
export interface ToolDefsBlock {
  count: number
  names: string[]
  descriptions: string[]  // per-tool one-line description (parallel to names)
  json: string  // pretty-printed JSON of the tools array
}

export interface MessageContent {
  id?: string              // stable per-block id used for #fragment deep-links
  text?: string
  codeBlock?: CodeSpan[][]
  listItems?: string[]
  orderedItems?: string[]
  collapsedText?: string   // System-prompt block, shown collapsed by default, expandable
  thinkingText?: string    // claude-code "thinking" block, collapsed by default under a "Thinking" label
  rawJson?: string         // raw JSON, hidden by default, toggleable
  toolCall?: ToolCallInfo  // assistant tool invocation (with matched result when available)
  toolDefs?: ToolDefsBlock // tool definitions, nested inside the System block as a sub-section
}

export interface Message {
  id: string
  /** Raw transcript-entry id (`_te_id`) this row was derived from. Present
   *  on branchable rows (user + assistant); absent on synthesized rows
   *  (e.g. the System prompt row). Used as the branch boundary key. */
  entryId?: string
  /** The conversation length AFTER this row — the branch anchor. The
   *  backend copies this many `conversation.jsonl` lines into a branched
   *  session. Undefined means "no anchor": the row cannot be branched from
   *  (legacy `transcript.jsonl` rows, and synthesized rows that have no
   *  conversation position). The branch button is gated on this field
   *  rather than `entryId`, because `entryId` is a render index while this
   *  is a real position in the conversation file. */
  convLen?: number
  agentName: string
  agentStatus: AgentStatus
  timestamp: string
  blocks: MessageContent[]
  /** Set on SYNTHETIC optimistic messages (pending-thinking, remote-thinking)
   *  to show the TypingIndicator while the local UI awaits the LLM response.
   *  Distinct from `streaming` — this is local optimistic state, not a
   *  transcript-entry flag. */
  isGenerating?: boolean
  /** Set to `true` when the derived message originates from a transcript entry
   *  with `streaming: true` (i.e. an `entry-update` event — the entry is still
   *  being written). Causes the TypingIndicator to render. Cleared (false or
   *  absent) once the entry is finalized via a normal `entry` event. Kept
   *  DISTINCT from `isGenerating` to avoid conflating transcript-streaming with
   *  the local optimistic-pending UI. */
  streaming?: boolean
  meta?: string            // e.g. model name, token usage
  /** Full transcript-entry payload for the "View raw JSON" modal. A
   *  provider function so the pretty-printed string is only computed when
   *  the user actually clicks the "View raw JSON" button — not on every
   *  render. A plain string is also accepted (for test fixtures). */
  rawJson?: string | (() => string)
  /** Marks a TRANSIENT output bubble: the response to a `kind:"slash"` send
   *  (command output) or a `kind:"answer"` send (an `ASK_HUMAN` answer the
   *  gateway consumed, so no turn runs and no transcript entry follows).
   *  These rows are NOT persisted — they never enter the
  *  transcript and vanish on reload. Rendered in a muted "command output"
   *  style with a "command output — not saved" label. Spliced into the
   *  message list at the position the command occupied in the conversation
   *  flow, so no reordering happens when new entries arrive later. */
  slashBubble?: boolean
  /** Overrides the bubble's muted tag when it is set. A slash-command bubble
   *  keeps the default "command output — not saved"; an `ASK_HUMAN` answer
   *  confirmation says "sent as the answer — not saved". */
  slashBubbleLabel?: string
  /** Discriminant for rows that are not ordinary conversation. Currently only
   *  'turn-failure': a turn that died before producing a reply. Absent on
   *  every other row, so existing consumers are unaffected. */
  kind?: 'turn-failure'
  /** Present iff `kind === 'turn-failure'`. `cause` is a closed kebab-case
   *  vocabulary from the backend (already mapped to user-facing text by the
   *  renderer), and `ref` joins this row to the full detail in seal.log. */
  turnFailure?: { headline: string; cause: string; ref: string }
}

// ── Cron ───────────────────────────────────────────────────────────────

/** A cron job summary from `GET /api/cron` (the list response).
 *  Omits `next_fire` (which requires a timezone load per job) and
 *  includes `consecutive_failures` (the signal that a job is failing). */
export interface CronJobSummary {
  id: string
  name: string
  schedule: string
  timezone: string | null
  prompt: string
  agent_def_id: string | null
  /** Optional provider override. `null` = use Seal's configured default. */
  provider: string | null
  /** Optional model override. `null` = use Seal's configured default. */
  model: string | null
  enabled: boolean
  one_shot: boolean
  created_at: string
  updated_at: string
  last_fire: string | null
  run_count: number
  consecutive_failures: number
}

/** A cron job detail from `GET /api/cron/:id`. Includes `next_fire`. */
export interface CronJobDetail extends CronJobSummary {
  next_fire: string | null
}

/** The input for `POST /api/cron` (create). Dedicated type so the client
 *  cannot set `created_at`, `run_count`, `consecutive_failures`, or
 *  `last_fire`. */
export interface CronJobInput {
  name: string
  schedule: string
  timezone?: string
  prompt: string
  agent_def_id?: string
  /** Optional; omit (or send "") to use Seal's configured default provider. */
  provider?: string | null
  /** Optional; omit (or send "") to use Seal's configured default model. */
  model?: string | null
  enabled?: boolean
  one_shot?: boolean
}

/** The input for `PUT /api/cron/:id` (update). All fields optional —
 *  only the supplied fields are patched. */
export interface CronJobUpdateInput {
  name?: string
  schedule?: string
  timezone?: string
  prompt?: string
  agent_def_id?: string
  /** Absent or `null` = leave unchanged; `""` = clear to the configured
   *  default; a name = set. */
  provider?: string | null
  /** Same three-way convention as `provider`. */
  model?: string | null
  enabled?: boolean
  one_shot?: boolean
}

/** The outcome of a cron create/update mutation. */
export type CronMutationResult =
  | { ok: true; job: CronJobDetail }
  | { ok: false; error: string }

// ── Machine CRUD ───────────────────────────────────────────────────────

/** A machine entry in the GET /api/machines list response. Mirrors the
 *  backend's per-entry JSON in the `machines` array. */
export interface MachineSummary {
  name: string
  host: string | null
  user: string | null
  port: number | null
  workspace: string | null
  is_default: boolean
  is_local: boolean
  selectable: boolean
  /** For an unusable machine, the reason text. null when selectable. */
  reason: string | null
  /** "host · user" for display, or "this machine" for local. */
  summary: string | null
}

/** A machine's full config as returned by GET /api/machines/:name. */
export interface MachineDetail {
  name: string
  host: string
  user: string
  port: number
  workspace: string
  is_default: boolean
  is_local: boolean
}

/** POST /api/machines request body. `port` is optional (defaults to 22
 *  when absent or null on the server). */
export interface MachineCreateInput {
  name: string
  host: string
  user: string
  port?: number
  workspace: string
}

/** PUT /api/machines/:name request body (partial patch). All fields
 *  optional — absent fields preserve the existing value. */
export interface MachineUpdateInput {
  host?: string
  user?: string
  port?: number
  workspace?: string
}

/** The outcome of a machine create or update mutation (matches
 *  CronMutationResult). */
export type MachineMutationResult =
  | { ok: true; machine: MachineDetail }
  | { ok: false; error: string }
