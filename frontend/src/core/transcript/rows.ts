/**
 * Transcript entries to the messages a transcript shows, processed
 * incrementally with a per-entry cache.
 *
 * The transcript is append-only: new entries arrive at the end and existing
 * entries are replaced in place (streaming updates). The renderer exploits
 * that structure to avoid re-computing every message on every event:
 *
 * - Per-entry message cache: each entry is processed once into `Message[]`
 *   and cached by entry id + object reference. When a streaming update
 *   replaces an entry (new object reference), only that entry is
 *   re-processed.
 * - Incremental tool-result index: new entries' tool_results are added to
 *   the existing map without re-scanning the full transcript. When a new
 *   tool_result arrives, previously-cached entries that have matching
 *   tool_use blocks are re-processed so their tool calls get the result.
 * - The session preamble (the "System Prompt" + "Tools" rows) is rendered
 *   by the first LLM request in the view and by no other entry, so the
 *   rows stay at the top of the session instead of re-appearing wherever
 *   the system prompt or the tool set changed mid-session.
 *
 * Callers create new arrays on every event but reuse entry object
 * references for unchanged entries, so reference equality (`===`) reliably
 * distinguishes new/changed entries from cached ones.
 */

import { labelFor } from './origin'

// ── Types ────────────────────────────────────────────────────────────────

export type AgentStatus = 'needs-input' | 'thinking' | 'idle' | 'completed'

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
  attachment?: AttachmentBlock // a file the person attached to their message
}

/** A file attached to a user message, as the transcript names it; never its bytes. */
export interface AttachmentBlock {
  kind: 'image' | 'file'
  attachmentId: string
  name: string
  mediaType: string
  size: number | null
}

/** The attachment blocks of a message's content, in order. */
export function extractAttachments(content: unknown): AttachmentBlock[] {
  if (!Array.isArray(content)) return []
  const out: AttachmentBlock[] = []
  for (const b of content as unknown[]) {
    if (typeof b !== 'object' || b === null) continue
    const o = b as Record<string, unknown>
    if ((o.type !== 'image' && o.type !== 'file') || typeof o.attachmentId !== 'string' || o.attachmentId === '') continue
    out.push({
      kind: o.type,
      attachmentId: o.attachmentId,
      name: typeof o.name === 'string' && o.name ? o.name : 'attachment',
      mediaType: typeof o.mediaType === 'string' ? o.mediaType : '',
      size: typeof o.size === 'number' && Number.isFinite(o.size) ? o.size : null,
    })
  }
  return out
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
  /** A conversation checkpoint: the summary text and how many messages it
   *  folded. Carried so the transcript renders it as a preamble row. */
  compaction?: { folded: number; summary: string }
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
   *  'turn-failure': a turn that died before producing a reply;
   *  'note': a short note from Seal about a command (the model was
   *  changed, a stop). Absent on
   *  every other row, so existing consumers are unaffected. */
  kind?: 'turn-failure' | 'note'
  /** Present iff `kind === 'turn-failure'`. `cause` is a closed kebab-case
   *  vocabulary from the backend (already mapped to user-facing text by the
   *  renderer), and `ref` joins this row to the full detail in seal.log. */
  turnFailure?: { headline: string; cause: string; ref: string }
}

// ── Helpers ──────────────────────────────────────────────────────────────

export interface ToolResultRecord {
  content: string
  isError: boolean | undefined
  exitCode: number | null
}

/** Format an ISO-8601 timestamp as `YYYY-MM-DD HH:MM:SS` in local time.
 *  Shows the date alongside the time so transcripts spanning multiple days
 *  are unambiguous. Local time matches prior `toLocaleTimeString` behavior. */
export function formatTimestamp(iso: string): string {
  const d = new Date(iso)
  const pad = (n: number) => String(n).padStart(2, '0')
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`
}

function tryParseJson(s: string): Record<string, unknown> | null {
  try {
    const v: unknown = JSON.parse(s)
    return typeof v === 'object' && v !== null ? (v as Record<string, unknown>) : null
  } catch {
    return null
  }
}

/** Parse a `TranscriptEntry.payload` value into a record. Handles both shapes:
 *  - the new object shape (reconstructed path sends `payload` as a JSON
 *    object, so it's already parsed — just cast),
 *  - the legacy string shape (the old `teLineToFrontend` path and WS stream
 *    entries still encode `payload` as a JSON string, so we `JSON.parse` it).
 *  Returns `null` for an unparseable string or a non-object value. */
export function tryParsePayload(p: TranscriptEntry['payload']): Record<string, unknown> | null {
  if (typeof p === 'string') return tryParseJson(p)
  if (p != null && typeof p === 'object') return p as Record<string, unknown>
  return null
}

export function extractTextFromContent(content: Array<{ type: string; text?: string }> | undefined): string | null {
  if (!content) return null
  const texts = content
    .filter((b) => b.type === 'text' && b.text)
    .map((b) => b.text!)
  return texts.length > 0 ? texts.join('\n') : null
}

/** Extract claude-code `type:"thinking"` blocks. Each such block carries the
 *  reasoning text in its `thinking` field (shape
 *  `{type:"thinking", thinking: string, signature?: string}`). Returns the
 *  non-empty thinking texts in document order, or [] when none are present. */
export function extractThinking(content: Array<{ type: string; thinking?: string }> | undefined): string[] {
  if (!content) return []
  return content
    .filter((b) => b.type === 'thinking' && b.thinking)
    .map((b) => b.thinking!)
}

export function extractToolCalls(
  content: Array<{ type: string; name?: string; id?: string; input?: unknown }> | undefined,
  results: Map<string, ToolResultRecord>,
): ToolCallInfo[] {
  if (!content) return []
  return content
    .filter((b) => b.type === 'tool_use' && b.name)
    .map((b, i) => {
      const id = b.id ?? `unknown-${i}`
      const r = results.get(id)
      return {
        id,
        name: b.name!,
        input: b.input,
        result: r?.content,
        resultIsError: r?.isError,
        exitCode: r?.exitCode,
      }
    })
}

/** Extract tool-definition name + description from a tools array. Returns
 *  two parallel arrays: names and descriptions (descriptions may be empty
 *  strings when absent). Handles both the Anthropic wire shape
 *  ({name, description, input_schema}) and the Ollama wire shape
 *  ({type:"function", function:{name, description, parameters}}). */
export function extractToolDefs(tools: unknown[]): { names: string[]; descriptions: string[] } {
  const names: string[] = []
  const descriptions: string[] = []
  for (const t of tools) {
    if (t == null || typeof t !== 'object') {
      names.push(JSON.stringify(t))
      descriptions.push('')
      continue
    }
    const o = t as Record<string, unknown>
    const name = typeof o.name === 'string' && o.name.length > 0 ? o.name : null
    const desc = typeof o.description === 'string' ? o.description : null
    if (name) {
      names.push(name)
      descriptions.push(desc ?? '')
      continue
    }
    const fn = o.function
    if (fn != null && typeof fn === 'object') {
      const f = fn as Record<string, unknown>
      const fnName = typeof f.name === 'string' && f.name.length > 0 ? f.name : null
      const fnDesc = typeof f.description === 'string' ? f.description : null
      if (fnName) {
        names.push(fnName)
        descriptions.push(fnDesc ?? '')
        continue
      }
    }
    names.push(JSON.stringify(o))
    descriptions.push('')
  }
  return { names, descriptions }
}

/** The id of the entry that renders the session preamble (the "System
 *  Prompt" and "Tools" rows) — the first LLM request in the view.
 *
 *  The preamble is the session's CONFIGURATION: it belongs at the top of
 *  the transcript, not in the middle of the conversation. The backend
 *  ships the system prompt and the tool definitions on every request
 *  entry where they CHANGED (the transcript's envelope-delta encoding),
 *  so a mid-session change — e.g. the agent catalog growing, or the
 *  project's instructions being edited — produced a second preamble group
 *  half-way down the session. Rendering that group inline made a
 *  "System Prompt" section pop up at the bottom of a long session the
 *  moment the user hit enter.
 *
 *  Opcode-invocation entries (SETUP_REPO, /skill load, approvals) are
 *  request-direction too, but they are not LLM requests — their payload
 *  carries the `op`/`harness` keys, which an LLM request payload never
 *  does. */
export function findPreambleId(entries: TranscriptEntry[]): string | undefined {
  for (const e of entries) {
    if (e.direction !== 'request') continue
    // Harness-internal entries (the synthetic continuation prompt) are
    // skipped by the renderer — they must not anchor the preamble.
    if (e.internal === true) continue
    const parsed = tryParsePayload(e.payload)
    if (parsed && !('op' in parsed) && !('harness' in parsed)) return e.id
  }
  return undefined
}

function parseExitCode(text: string): number | null {
  const m = text.match(/\[exit code:\s*(\d+)\]\s*$/)
  return m ? parseInt(m[1]!, 10) : null
}

function formatToolResultContent(content: unknown): string {
  if (content == null) return ''
  if (typeof content === 'string') return content
  if (Array.isArray(content)) {
    return content
      .map((b) => {
        if (b && typeof b === 'object') {
          const o = b as { type?: string; text?: string; tag?: string; contents?: string }
          if (o.type === 'text' && typeof o.text === 'string') return o.text
          if (o.tag === 'TrpText' && typeof o.contents === 'string') return o.contents
        }
        if (typeof b === 'string') return b
        return JSON.stringify(b)
      })
      .join('\n')
  }
  return JSON.stringify(content, null, 2)
}

/**
 * The user-facing cause line for a failure entry.
 *
 * Mirrors the backend's `renderCause` (Seal.Transcript.TurnFailure). The wire
 * carries a closed kebab-case vocabulary; an unknown value is returned as-is
 * so a newer server's cause still displays against an older client.
 */
function renderCauseLabel(cause: string): string {
  switch (cause) {
    case 'unicode': return 'UnicodeException'
    case 'no-space': return 'resource exhausted (No space left on device)'
    case 'too-many-files': return 'resource exhausted (Too many open files)'
    case 'transcript-dead': return 'session transcript unavailable'
    case 'provider-unresolved': return 'model provider could not be resolved'
    case 'context-too-large': return 'context window exceeded'
    default: return cause.startsWith('other:') ? cause.slice('other:'.length) : cause
  }
}

// ── Per-entry processing ─────────────────────────────────────────────────

/** Per-entry processing context — the shared state needed to process a
 *  single entry into `Message[]`. */
interface ProcessContext {
  toolResults: Map<string, ToolResultRecord>
  /** Id of the entry that renders the session preamble (the "System
   *  Prompt" and "Tools" rows) — the first LLM request in the view. */
  preambleId: string | undefined
}

/** The note a command left: a model change or a stop; null for any other entry. */
function commandNote(parsed: Record<string, unknown>): { what: 'model' | 'stop'; text: string } | null {
  const change = parsed.modelChange as { provider?: unknown; model?: unknown } | null | undefined
  if (change && typeof change === 'object' && typeof change.model === 'string') {
    const provider = typeof change.provider === 'string' && change.provider ? ` (${change.provider})` : ''
    return { what: 'model', text: `Model changed to ${change.model}${provider}` }
  }
  const stop = parsed.stopNote as { cancelledRuns?: unknown } | null | undefined
  if (stop && typeof stop === 'object') {
    const n = typeof stop.cancelledRuns === 'number' ? stop.cancelledRuns : 0
    return { what: 'stop', text: n === 0 ? 'Stopped. Nothing was running.' : `Stopped ${n} delegated ${n === 1 ? 'run' : 'runs'}.` }
  }
  return null
}

/** Process a single transcript entry into `Message[]`, using the shared
 *  tool-result index and dedup sets from the processing context. This is
 *  the per-entry function extracted from `transcriptToMessages` — it's
 *  called once per entry and cached by id. */
function processEntry(e: TranscriptEntry, ctx: ProcessContext): Message[] {
  const ts = formatTimestamp(e.timestamp)
  const rawJson: () => string = () => e.raw || (typeof e.payload === "string" ? e.payload : JSON.stringify(e.payload, null, 2))
  const messages: Message[] = []

  // Skip harness-internal entries (e.g. the synthetic continuation
  // prompt appended after a StopMaxTokens truncation). These are
  // system-injected messages that should not appear as user bubbles.
  if (e.internal === true) return []

  if (e.direction === 'request') {
    const parsed = tryParsePayload(e.payload)
    if (parsed) {
      // A durable context-truncation outcome line: a line Seal said in the
      // session. It is a note so it survives at every fold level and is never
      // counted as a model reply.
      const sessionNotice = typeof parsed.sessionNotice === 'string' ? parsed.sessionNotice : null
      if (sessionNotice) {
        messages.push({
          id: e.id + '-session-notice',
          entryId: e.id,
          agentName: 'Seal',
          agentStatus: 'idle',
          timestamp: ts,
          kind: 'note',
          blocks: [{ id: 'session-notice-' + e.id, text: sessionNotice }],
          rawJson,
        })
        return messages
      }
      // A conversation checkpoint: the summary the model received in place of
      // the folded history. Fail closed when the payload is malformed.
      const compaction = parsed.compaction as { summary?: unknown; folded?: unknown } | undefined
      if (compaction && typeof compaction.summary === 'string' && typeof compaction.folded === 'number') {
        messages.push({
          id: e.id + '-compaction',
          entryId: e.id,
          agentName: 'Conversation checkpoint',
          agentStatus: 'idle',
          timestamp: ts,
          blocks: [{ id: 'compaction-' + e.id, text: compaction.summary }],
          compaction: { folded: compaction.folded, summary: compaction.summary },
          rawJson,
        })
        return messages
      }
      // Turn-failure entry (backend: Seal.Transcript.TurnFailure, written by
      // reportTurnFailure). Rendered as its own message kind so it is visually
      // distinct from assistant text and from tool results.
      //
      // Recognition keys on `payload.failure`, NOT on `harness`: the gateway
      // hardcodes `harness` to null for reconstructed entries, and the
      // backend already uses `harness` as an agent-label fallback.
      //
      // No `role="alert"` on this row: transcript rows render through
      // useVirtualWindow, which unmounts and remounts them while scrolling,
      // so a live region here would re-announce the failure on every pass.
      // The live banner owns role="alert"; this durable entry is static text.
      const failure = parsed.failure as
        { headline?: string; cause?: string; ref?: string } | undefined
      if (failure) {
        const headline = typeof failure.headline === 'string' ? failure.headline : 'the turn failed'
        const ref = typeof failure.ref === 'string' ? failure.ref : ''
        // An unrecognised cause is rendered raw rather than dropped, so an
        // older client against a newer server still shows something.
        const cause = typeof failure.cause === 'string' ? renderCauseLabel(failure.cause) : ''
        messages.push({
          id: e.id + '-turn-failure',
          entryId: e.id,
          convLen: e.convLen ?? undefined,
          agentName: 'Turn failed',
          agentStatus: 'idle',
          timestamp: ts,
          kind: 'turn-failure',
          blocks: [{
            id: 'failure-' + e.id,
            text: `\u26a0 Turn failed \u2014 ${headline}`,
          }],
          turnFailure: { headline, cause, ref },
          rawJson,
        })
        return messages
      }
      // A note about a command: a model change (`/model use`, the model
      // picker) names the new model; a stop says what it stopped.
      const note = commandNote(parsed)
      if (note) {
        messages.push({
          id: `${e.id}-${note.what}`,
          entryId: e.id,
          agentName: 'Seal',
          agentStatus: 'idle',
          timestamp: ts,
          kind: 'note',
          blocks: [{ id: `${note.what}-${e.id}`, text: note.text }],
          rawJson,
        })
        return messages
      }
      const opName = (parsed.op as { name?: string } | undefined)?.name
      const isSkillLoad = opName === 'SKILL_LOAD' || (opName === 'SKILL_MANAGE' && (parsed.input as { action?: string } | undefined)?.action === 'load')
      if (isSkillLoad && parsed.result) {
        const input = parsed.input as { id?: string } | undefined
        const result = parsed.result as { body?: string; description?: string; id?: string } | undefined
        const body = result?.body ?? ''
        const channel = e.channel
        const tc: ToolCallInfo = {
          id: 'skillload-' + e.id,
          name: opName === 'SKILL_MANAGE' ? 'SKILL_MANAGE' : 'SKILL_LOAD',
          input: input ?? {},
          result: body,
          resultIsError: false,
        }
        messages.push({
          id: e.id + '-skillload',
          entryId: e.id,
          convLen: e.convLen ?? undefined,
          agentName: channel ? `Skill · ${channel}` : 'Skill',
          agentStatus: 'completed',
          timestamp: ts,
          blocks: [{ id: 'tc-skillload-' + e.id, toolCall: tc }],
          rawJson,
        })
        return messages
      }
      if (opName === 'SETUP_REPO' && parsed.result) {
        const input = parsed.input as { url?: string; branch?: string } | undefined
        const result = parsed.result as { status?: string; target?: string } | undefined
        const status = result?.status ?? ''
        const target = result?.target ?? ''
        // The requested branch lives in the recorded opcode INPUT (the
        // result carries only {status, target}) — so a branch-aware clone
        // or switch is visible in the summary, not just in the raw JSON.
        // `input` is untrusted JSON straight from the transcript: the
        // backend treats a non-string branch as absent, so guard the type
        // here too (a `.trim()` on a number would throw during render).
        const branch = typeof input?.branch === 'string' ? input.branch.trim() : ''
        const branchNote = branch ? ` (branch ${branch})` : ''
        const summary = status === 'cloned' ? `Cloned into ${target}${branchNote}`
                      : status === 'noop' ? `Repo already exists — ${target}${branchNote}`
                      : status === 'switched' ? `Switched to ${branch || 'branch'} — ${target}`
                      : status === 'conflict' ? `Conflict at ${target}`
                      : status === 'failed' ? 'Clone failed'
                      : status
        const channel = e.channel
        const tc: ToolCallInfo = {
          id: 'setuprepo-' + e.id,
          name: 'SETUP_REPO',
          input: input ?? {},
          result: summary,
          resultIsError: status === 'failed' || status === 'conflict',
        }
        messages.push({
          id: e.id + '-setuprepo',
          entryId: e.id,
          convLen: e.convLen ?? undefined,
          agentName: channel ? `Repo · ${channel}` : 'Repo',
          agentStatus: status === 'failed' ? 'idle' : 'completed',
          timestamp: ts,
          blocks: [{ id: 'tc-setuprepo-' + e.id, toolCall: tc }],
          rawJson,
        })
        return messages
      }
      if (parsed.approval) {
        const opName = (parsed.op as { name?: string } | undefined)?.name ?? 'Unknown'
        const scope = (parsed.approval as { scope?: string }).scope ?? 'unknown'
        const isReject = scope === 'rejected'
        const label = isReject
          ? `Rejected: ${opName}`
          : `Approved: ${opName} (${scope})`
        messages.push({
          id: e.id + '-approval',
          agentName: 'Approval',
          agentStatus: 'completed',
          timestamp: ts,
          blocks: [{ id: 'appr-' + e.id, text: label }],
          rawJson,
        })
        return messages
      }
      // The session preamble (System Prompt + Tools rows) is rendered by
      // the first LLM request in the view — and by no other entry. See
      // `findPreambleId`.
      if (ctx.preambleId === e.id) {
        const sysPrompt = parsed.system as string | undefined
        const tools = parsed.tools
        const hasTools = Array.isArray(tools) && tools.length > 0
        const toolDefsBlock = hasTools
          ? (() => {
              const { names, descriptions } = extractToolDefs(tools)
              return { count: names.length, names, descriptions, json: JSON.stringify(tools, null, 2) }
            })()
          : undefined
        if (sysPrompt) {
          messages.push({
            id: e.id + '-sys',
            agentName: 'System Prompt',
            agentStatus: 'idle',
            timestamp: ts,
            blocks: [{ id: 'sys-' + e.id, collapsedText: sysPrompt }],
            rawJson,
          })
        }
        if (toolDefsBlock) {
          messages.push({
            id: e.id + '-tools',
            agentName: 'Tools',
            agentStatus: 'idle',
            timestamp: ts,
            blocks: [{ id: 'tools-' + e.id, toolDefs: toolDefsBlock }],
            rawJson,
          })
        }
      }
      const msgs = parsed.messages as Array<{ role: string; content: Array<{ type: string; text?: string; thinking?: string; name?: string; id?: string; input?: unknown }> }> | undefined
      if (msgs && msgs.length > 0) {
        const msg = msgs[msgs.length - 1]!
        const textParts = extractTextFromContent(msg.content)
        const thinkingParts = extractThinking(msg.content)
        const toolCalls = extractToolCalls(msg.content, ctx.toolResults)
        if (msg.role === 'user') {
          const attachments = extractAttachments(msg.content)
          if (textParts || attachments.length > 0) {
            messages.push({
              id: e.id + '-user',
              entryId: e.id,
              convLen: e.convLen ?? undefined,
              // Never "You · agent:<sid>" for a message another session sent:
              // see `labelFor`.
              agentName: labelFor({ channel: e.channel, userId: e.userId }),
              agentStatus: 'completed',
              timestamp: ts,
              blocks: [
                ...(textParts ? [{ id: 'u-' + e.id, text: textParts }] : []),
                ...attachments.map((a, i) => ({ id: `att-${e.id}-${i}`, attachment: a })),
              ],
              meta: parsed.model as string | undefined,
              rawJson,
            })
          }
        } else if (msg.role === 'assistant') {
          const blocks: MessageContent[] = []
          thinkingParts.forEach((tk, i) =>
            blocks.push({ id: 'tk-' + e.id + '-' + i, thinkingText: tk }))
          if (textParts) blocks.push({ id: 'a-' + e.id + '-text', text: textParts })
          for (const tc of toolCalls) blocks.push({ id: 'tc-' + tc.id, toolCall: tc })
          if (blocks.length > 0) {
            messages.push({
              id: e.id + '-asst',
              entryId: e.id,
              convLen: e.convLen ?? undefined,
              agentName: e.model ?? 'Assistant',
              agentStatus: 'completed',
              timestamp: ts,
              blocks,
              rawJson,
            })
          }
        }
      }
    } else {
      messages.push({
        id: e.id,
        agentName: 'You',
        agentStatus: 'completed',
        timestamp: ts,
        blocks: [{ id: 'raw-' + e.id, text: typeof e.payload === 'string' ? e.payload : JSON.stringify(e.payload) }],
        rawJson,
      })
    }
  } else {
    // Response
    const parsed = tryParsePayload(e.payload)
    if (parsed) {
      const content = parsed.content as Array<{ type: string; text?: string; thinking?: string; name?: string; id?: string; input?: unknown }> | undefined
      const textParts = extractTextFromContent(content)
      const thinkingParts = extractThinking(content)
      const toolCalls = extractToolCalls(content, ctx.toolResults)
      const usage = parsed.usage as { input_tokens?: number; output_tokens?: number } | undefined
      const usageMeta = usage
        ? `${usage.input_tokens ?? 0} in / ${usage.output_tokens ?? 0} out tokens`
        : undefined

      const blocks: MessageContent[] = []
      thinkingParts.forEach((tk, i) =>
        blocks.push({ id: 'r-' + e.id + '-tk-' + i, thinkingText: tk }))
      if (textParts) blocks.push({ id: 'r-' + e.id + '-text', text: textParts })
      for (const tc of toolCalls) blocks.push({ id: 'tc-' + tc.id, toolCall: tc })
      // A response with nothing in it and no stop reason is not a reply from
      // the model (a real reply always says why it stopped): leave no row.
      if (blocks.length === 0 && (parsed.stop === null || parsed.stop === undefined)) return messages
      if (blocks.length === 0) {
        const stopReason = parsed.stop as string | undefined
        const isEmptyMaxTokens = stopReason === 'max_tokens'
        blocks.push({
          id: 'r-' + e.id + '-empty',
          text: isEmptyMaxTokens ? '(truncated — continuing…)' : '(empty response)',
        })
      }

      messages.push({
        id: e.id,
        entryId: e.id,
        convLen: e.convLen ?? undefined,
        agentName: e.model ?? e.harness ?? 'Assistant',
        agentStatus: 'completed',
        timestamp: ts,
        blocks,
        meta: usageMeta,
        rawJson,
        streaming: e.streaming,
      })
    } else {
      messages.push({
        id: e.id,
        agentName: e.harness ?? e.model ?? 'Assistant',
        agentStatus: 'completed',
        timestamp: ts,
        blocks: [{ id: 'raw-' + e.id, text: typeof e.payload === 'string' ? e.payload : JSON.stringify(e.payload) }],
        rawJson,
        streaming: e.streaming,
      })
    }
  }
  return messages
}

// ── Incremental renderer ─────────────────────────────────────────────────

/** Extract tool_use_ids from a cached message array — used to find which
 *  cached entries need re-processing when a new tool_result arrives. */
function extractToolUseIds(msgs: Message[]): Set<string> {
  const ids = new Set<string>()
  for (const m of msgs) {
    for (const b of m.blocks) {
      if (b.toolCall) ids.add(b.toolCall.id)
    }
  }
  return ids
}

/** Extract tool_result ids from an entry's payload. */
function extractToolResultIds(e: TranscriptEntry): Set<string> {
  const ids = new Set<string>()
  const parsed = tryParsePayload(e.payload)
  if (!parsed) return ids
  const msgs = parsed.messages as Array<{ role: string; content: unknown }> | undefined
  if (msgs) {
    for (const m of msgs) {
      if (m.role !== 'user' || !Array.isArray(m.content)) continue
      for (const b of m.content as Array<{ type: string; tool_use_id?: string }>) {
        if (b.type === 'tool_result' && b.tool_use_id) ids.add(b.tool_use_id)
      }
    }
  }
  const respContent = parsed.content as Array<{ type: string; tool_use_id?: string }> | undefined
  if (respContent) {
    for (const b of respContent) {
      if (b.type === 'tool_result' && b.tool_use_id) ids.add(b.tool_use_id)
    }
  }
  return ids
}

/** Cached entry: the entry reference and its derived messages. */
interface CachedEntry {
  entry: TranscriptEntry
  messages: Message[]
}

/** Mutable state for incremental transcript rendering, persisted across
 *  renders in a `useRef`. */
export class TranscriptRenderer {
  private cache: Map<string, CachedEntry> = new Map()
  private toolResults: Map<string, ToolResultRecord> = new Map()
  /** The entry that rendered the session preamble in the last update —
   *  re-processed when the anchor moves so the preamble rows follow it. */
  private preambleId: string | undefined = undefined
  /** The id of the first entry of the last view. The preamble anchor can
 *  only move when it changes (the view grew upwards or was replaced), so
 *  the anchor is recomputed only then — keeping the (large) preamble
 *  payload parse off the per-event path. */
  private firstEntryId: string | undefined = undefined
  private lastSessionId: string | null = null

  /** Process the full entries array and return the derived messages.
   *  Only new or changed entries are processed; cached entries are reused. */
  update(entries: TranscriptEntry[], sessionId: string): Message[] {
    if (entries.length === 0) {
      this.reset()
      return []
    }

    // Detect session change by sessionId, not first entry id. All sessions
    // that clone the same repo share the same first entry id (e.g.,
    // '1-setuprepo'), so comparing firstEntryId fails to detect the change.
    if (this.lastSessionId !== null && sessionId !== this.lastSessionId) {
      this.reset()
    }
    this.lastSessionId = sessionId

    // The session preamble (the "System Prompt" + "Tools" rows) is
    // rendered by the first LLM request in the view — and by no other
    // entry. See `findPreambleId`.
    //
    // The anchor can only MOVE when the view's first entry changes (the
    // anchor is the first LLM request, so anything before it is an opcode
    // entry at the start of the view). It can also APPEAR while the view
    // grows: a view that starts with opcode entries only (a session that
    // has not sent anything yet) gets its first LLM request later. So the
    // anchor is recomputed while there is none.
    const firstEntryId = entries[0]?.id
    const hadPreamble = this.preambleId
    if (firstEntryId !== this.firstEntryId || this.preambleId === undefined) {
      this.firstEntryId = firstEntryId
      this.preambleId = findPreambleId(entries)
    }
    const preambleId = this.preambleId
    const ctx: ProcessContext = {
      toolResults: this.toolResults,
      preambleId,
    }

    // First pass: identify new/changed entries and update tool result index.
    const changedIds: Set<string> = new Set()
    const newToolResultIds: Set<string> = new Set()
    const currentIds: Set<string> = new Set()

    for (const e of entries) {
      currentIds.add(e.id)
      const cached = this.cache.get(e.id)

      // Check if entry is unchanged (same reference → same content).
      if (cached !== undefined && cached.entry === e) {
        // Entry unchanged — reuse cache. But still check for new tool results
        // in case this entry was the first to carry them.
        continue
      }

      // Entry is new or changed (different reference or not in cache).
      changedIds.add(e.id)

      // Extract new tool_results from this entry.
      const resultIds = extractToolResultIds(e)
      for (const rid of resultIds) {
        if (!this.toolResults.has(rid)) newToolResultIds.add(rid)
      }
      // Update the tool result index for this entry.
      this.updateToolResults(e)
    }

    // Remove evicted entries from cache (streaming placeholder eviction).
    for (const id of this.cache.keys()) {
      if (!currentIds.has(id)) {
        this.cache.delete(id)
      }
    }

    // If new tool_results arrived, find cached entries that have tool_use
    // blocks with matching ids and mark them for re-processing.
    if (newToolResultIds.size > 0) {
      for (const [entryId, cached] of this.cache) {
        if (changedIds.has(entryId)) continue
        const toolUseIds = extractToolUseIds(cached.messages)
        for (const newId of newToolResultIds) {
          if (toolUseIds.has(newId)) {
            changedIds.add(entryId)
            break
          }
        }
      }
    }

    // The preamble anchor moved (older entries were prepended, or the view
    // was replaced): re-process the previous anchor so it stops rendering
    // the preamble rows, and the new anchor so it renders them. An anchor
    // that stayed keeps its messages (a replaced entry object is already
    // re-processed above), so its rows stay the same objects.
    if (hadPreamble !== preambleId) {
      if (hadPreamble !== undefined) changedIds.add(hadPreamble)
      if (preambleId !== undefined) changedIds.add(preambleId)
    }

    // Process all changed entries.
    for (const e of entries) {
      if (changedIds.has(e.id)) {
        this.cache.set(e.id, { entry: e, messages: processEntry(e, ctx) })
      }
    }

    // Rebuild the message array from the cache in entry order.
    const messages: Message[] = []
    for (const e of entries) {
      const cached = this.cache.get(e.id)
      if (cached) messages.push(...cached.messages)
    }
    return messages
  }

  /** The messages the last update made from one entry. */
  messagesFor(entryId: string): readonly Message[] {
    return this.cache.get(entryId)?.messages ?? []
  }

  private reset(): void {
    this.cache.clear()
    this.toolResults.clear()
    this.preambleId = undefined
    this.firstEntryId = undefined
  }

  /** Update the tool result index with tool_results from an entry. */
  private updateToolResults(e: TranscriptEntry): void {
    const parsed = tryParsePayload(e.payload)
    if (!parsed) return
    const msgs = parsed.messages as Array<{ role: string; content: unknown }> | undefined
    if (msgs) {
      for (const m of msgs) {
        if (m.role !== 'user' || !Array.isArray(m.content)) continue
        for (const b of m.content as Array<{ type: string; tool_use_id?: string; content?: unknown; is_error?: boolean }>) {
          if (b.type === 'tool_result' && b.tool_use_id) {
            const raw = formatToolResultContent(b.content)
            this.toolResults.set(b.tool_use_id, {
              content: raw,
              isError: b.is_error,
              exitCode: parseExitCode(raw),
            })
          }
        }
      }
    }
    const respContent = parsed.content as Array<{ type: string; tool_use_id?: string; content?: unknown; is_error?: boolean }> | undefined
    if (respContent) {
      for (const b of respContent) {
        if (b.type === 'tool_result' && b.tool_use_id) {
          const raw = formatToolResultContent(b.content)
          this.toolResults.set(b.tool_use_id, {
            content: raw,
            isError: b.is_error,
            exitCode: parseExitCode(raw),
          })
        }
      }
    }
  }
}

const MAX_CACHED_RENDERERS = 8

/** LRU cache of per-session renderers, persisted across session switches
 *  in a module-level ref. Each renderer retains its per-entry message cache,
 *  tool-result index, and dedup state. When the cache is full, the
 *  least-recently-used renderer is evicted. */
class RendererCache {
  private map: Map<string, TranscriptRenderer> = new Map()

  get(sessionId: string): TranscriptRenderer {
    const r = this.map.get(sessionId)
    if (r) {
      // Move to end (most recently used).
      this.map.delete(sessionId)
      this.map.set(sessionId, r)
      return r
    }
    const fresh = new TranscriptRenderer()
    this.map.set(sessionId, fresh)
    if (this.map.size > MAX_CACHED_RENDERERS) {
      // Evict oldest (first entry in insertion order).
      const oldest = this.map.keys().next().value
      if (oldest) this.map.delete(oldest)
    }
    return fresh
  }
}

/** Module-level singleton — survives re-mounts and session switches. */
let globalRendererCache: RendererCache | null = null

/** The renderer for one session. Up to MAX_CACHED_RENDERERS sessions keep
 *  their per-entry message cache (least recently used dropped first), so
 *  switching back to a session processes only the entries it gained. */
export function rendererFor(sessionId: string): TranscriptRenderer {
  if (globalRendererCache === null) {
    globalRendererCache = new RendererCache()
  }
  return globalRendererCache.get(sessionId)
}

/** Forget every session's renderer. Test-only. */
export function resetRenderersForTests(): void {
  globalRendererCache = null
}
