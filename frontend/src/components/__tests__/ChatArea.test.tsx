import { describe, it, expect, vi, beforeEach } from 'vitest'
import { render, screen, fireEvent, cleanup, act, waitFor } from '@testing-library/react'
import { ChatArea, transcriptToMessages, providerFromRuntime } from '../ChatArea'
import type { Agent, Message, SessionInfo, ToolCallInfo, TranscriptEntry } from '../../types'
import { WS_RECONNECT_ALERT_THRESHOLD } from '../../types/stream'
import type { StreamStatus } from '../../types/stream'

// ── Helpers ────────────────────────────────────────────────────────────────

function makeAgent(overrides: Partial<Agent> = {}): Agent {
  return {
    id: 'agent-1',
    name: 'Seal',
    status: 'idle',
    tokenCount: '0',
    ...overrides,
  }
}

function makeSession(overrides: Partial<SessionInfo> = {}): SessionInfo {
  return {
    id: 's1',
    agent: null,
    runtime: 'session:anthropic',
    machine: 'local',
    model: 'claude-sonnet-4-20250514',
    lastActive: new Date().toISOString(),
    createdAt: new Date('2024-01-01T00:00:00Z').toISOString(),
    description: null,
    autoSummary: null,
    firstMessageSnippet: null,
    channel: null,
    channelUserId: null,
    lastUserMessageAt: null,
    repoUrl: null,
    ...overrides,
  }
}

function makeEntry(overrides: Partial<TranscriptEntry> = {}): TranscriptEntry {
  return {
    id: 'e1',
    timestamp: '2024-06-01T12:00:00Z',
    direction: 'request',
    payload: '{}',
    harness: null,
    model: null,
    channel: null,
    userId: null,
    internal: null,
    raw: '{}',
    ...overrides,
  }
}

/** A 3-entry transcript: user request, assistant response with a tool_use,
 *  then a user request carrying the matching tool_result. */
function threeEntryTranscript(): TranscriptEntry[] {
  return [
    makeEntry({
      id: 'e1',
      direction: 'request',
      payload: JSON.stringify({
        model: 'claude-sonnet-4-20250514',
        system: 'You are a helpful assistant.',
        messages: [
          { role: 'user', content: [{ type: 'text', text: 'Hello, please list files.' }] },
        ],
      }),
      raw: JSON.stringify({
        _te_id: 'e1',
        _te_direction: 'request',
        _te_payload: '…',
        _te_timestamp: '2024-06-01T12:00:00Z',
      }),
    }),
    makeEntry({
      id: 'e2',
      direction: 'response',
      model: 'claude-sonnet-4-20250514',
      payload: JSON.stringify({
        model: 'claude-sonnet-4-20250514',
        content: [
          { type: 'text', text: 'Let me list the files.' },
          { type: 'tool_use', id: 'tool-1', name: 'shell', input: { command: 'ls' } },
        ],
        usage: { input_tokens: 10, output_tokens: 5 },
      }),
      raw: JSON.stringify({ _te_id: 'e2', _te_direction: 'response' }),
    }),
    makeEntry({
      id: 'e3',
      direction: 'request',
      payload: JSON.stringify({
        model: 'claude-sonnet-4-20250514',
        messages: [
          {
            role: 'user',
            content: [
              {
                type: 'tool_result',
                tool_use_id: 'tool-1',
                content: 'file_a.txt\nfile_b.txt',
                is_error: false,
              },
            ],
          },
        ],
      }),
      raw: JSON.stringify({ _te_id: 'e3', _te_direction: 'request' }),
    }),
  ]
}

beforeEach(() => {
  cleanup()
  if (typeof window !== 'undefined' && window.location.hash !== '') {
    window.history.replaceState(null, '', window.location.pathname)
  }
})

// ── transcriptToMessages ────────────────────────────────────────────────────

describe('transcriptToMessages', () => {
  it('maps a TranscriptEntry[] to Message[] — text block, system prompt, tool call matched with result', () => {
    const msgs = transcriptToMessages(threeEntryTranscript())
    // Expect: System row, user row (e1), assistant row with tool call (e2), then
    // e3's request carries the tool_result but its last message is a user with
    // a tool_result content (no text) — so no user-text row for e3.
    const agents = msgs.map((m) => m.agentName)
    expect(agents).toContain('System Prompt')
    expect(agents).toContain('You')
    expect(agents).toContain('claude-sonnet-4-20250514')

    // The assistant row carries a tool_call block whose result is matched.
    const asst = msgs.find((m) => m.agentName === 'claude-sonnet-4-20250514')!
    expect(asst).toBeTruthy()
    const tcBlock = asst.blocks.find((b) => b.toolCall !== undefined)
    expect(tcBlock).toBeTruthy()
    expect(tcBlock!.toolCall!.name).toBe('shell')
    expect(tcBlock!.toolCall!.result).toBe('file_a.txt\nfile_b.txt')
    expect(tcBlock!.toolCall!.resultIsError).toBe(false)
  })

  it('emits a Tools row with names + descriptions + JSON separate from System', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 't1',
        direction: 'request',
        payload: JSON.stringify({
          system: 'sys',
          tools: [
            { name: 'shell', description: 'run a shell command', input_schema: { type: 'object' } },
            { name: 'read', description: 'read a file', input_schema: { type: 'object' } },
          ],
          messages: [{ role: 'user', content: [{ type: 'text', text: 'hi' }] }],
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    const sysRow = msgs.find((m) => m.agentName === 'System Prompt')
    expect(sysRow).toBeTruthy()
    expect(sysRow!.blocks.find((b) => b.toolDefs !== undefined)).toBeUndefined()
    const toolsRow = msgs.find((m) => m.agentName === 'Tools')
    expect(toolsRow).toBeTruthy()
    const block = toolsRow!.blocks.find((b) => b.toolDefs !== undefined)!
    expect(block).toBeTruthy()
    expect(block.toolDefs!.count).toBe(2)
    expect(block.toolDefs!.names).toEqual(['shell', 'read'])
    expect(block.toolDefs!.descriptions).toEqual(['run a shell command', 'read a file'])
    // Full JSON carries both tool definitions (name + description, input_schema stripped by backend).
    const parsed = JSON.parse(block.toolDefs!.json)
    expect(Array.isArray(parsed)).toBe(true)
    expect(parsed).toHaveLength(2)
    expect(parsed[0]!.name).toBe('shell')
  })

  it('emits a Tools row from Anthropic wire shape', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'a1',
        direction: 'request',
        payload: JSON.stringify({
          system: 'sys',
          tools: [
            { name: 'shell', description: 'sh', input_schema: { type: 'object' } },
          ],
          messages: [{ role: 'user', content: [{ type: 'text', text: 'hi' }] }],
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    const toolsRow = msgs.find((m) => m.agentName === 'Tools')
    expect(toolsRow).toBeTruthy()
    const block = toolsRow!.blocks.find((b) => b.toolDefs !== undefined)!
    expect(block.toolDefs!.names).toEqual(['shell'])
    expect(block.toolDefs!.descriptions).toEqual(['sh'])
  })

  it('emits a Tools row from Ollama-style function wrappers', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'o1',
        direction: 'request',
        payload: JSON.stringify({
          system: 'sys',
          tools: [
            { type: 'function', function: { name: 'web_search', description: 'search the web', parameters: { type: 'object' } } },
          ],
          messages: [{ role: 'user', content: [{ type: 'text', text: 'hi' }] }],
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    const toolsRow = msgs.find((m) => m.agentName === 'Tools')
    expect(toolsRow).toBeTruthy()
    const block = toolsRow!.blocks.find((b) => b.toolDefs !== undefined)!
    expect(block.toolDefs!.names).toEqual(['web_search'])
    expect(block.toolDefs!.descriptions).toEqual(['search the web'])
  })

  it('deduplicates System + Tools rows by content — identical values render once', () => {
    const tools = [{ name: 'shell', description: 'sh', input_schema: {} }]
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'd1',
        direction: 'request',
        payload: JSON.stringify({ system: 'sys', tools, messages: [{ role: 'user', content: [{ type: 'text', text: 'first' }] }] }),
        raw: '{}',
      }),
      makeEntry({
        id: 'd2',
        direction: 'response',
        model: 'm',
        payload: JSON.stringify({ content: [{ type: 'text', text: 'ok' }] }),
        raw: '{}',
      }),
      makeEntry({
        id: 'd3',
        direction: 'request',
        payload: JSON.stringify({ system: 'sys', tools, messages: [{ role: 'user', content: [{ type: 'text', text: 'second' }] }] }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    // Deduplication — identical system+tools values render only once.
    expect(msgs.filter((m) => m.agentName === 'System Prompt')).toHaveLength(1)
    expect(msgs.filter((m) => m.agentName === 'Tools')).toHaveLength(1)
  })

  it('renders rows only when fields are present (backend omits unchanged fields)', () => {
    const tools = [{ name: 'shell', description: 'sh', input_schema: {} }]
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'p1',
        direction: 'request',
        payload: JSON.stringify({ system: 'sys', tools, messages: [{ role: 'user', content: [{ type: 'text', text: 'first' }] }] }),
        raw: '{}',
      }),
      makeEntry({
        id: 'p2',
        direction: 'response',
        model: 'm',
        payload: JSON.stringify({ content: [{ type: 'text', text: 'ok' }] }),
        raw: '{}',
      }),
      // Second request: system OMITTED (unchanged), tools OMITTED (unchanged).
      makeEntry({
        id: 'p3',
        direction: 'request',
        payload: JSON.stringify({ messages: [{ role: 'user', content: [{ type: 'text', text: 'second' }] }] }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    // Only the first request carries system+tools; the second omits both.
    expect(msgs.filter((m) => m.agentName === 'System Prompt')).toHaveLength(1)
    expect(msgs.filter((m) => m.agentName === 'Tools')).toHaveLength(1)
  })

  it('renders the System Prompt row only once, at the top of the session', () => {
    const tools = [{ name: 'shell', description: 'sh', input_schema: {} }]
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'c1',
        direction: 'request',
        payload: JSON.stringify({ system: 'sys-A', tools, messages: [{ role: 'user', content: [{ type: 'text', text: 'first' }] }] }),
        raw: '{}',
      }),
      makeEntry({
        id: 'c2',
        direction: 'response',
        model: 'm',
        payload: JSON.stringify({ content: [{ type: 'text', text: 'ok' }] }),
        raw: '{}',
      }),
      // Second request: system CHANGED to 'sys-B'; tools unchanged (omitted
      // by the backend's delta encoding, but we include them here so the
      // test covers the changed-value case).
      makeEntry({
        id: 'c3',
        direction: 'request',
        payload: JSON.stringify({ system: 'sys-B', tools, messages: [{ role: 'user', content: [{ type: 'text', text: 'second' }] }] }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    // The session preamble is rendered ONCE, by the first LLM request —
    // a mid-session change does NOT add a second System Prompt row
    // half-way down the conversation (that row used to pop up at the
    // bottom of a long session the moment the user hit enter).
    expect(msgs.filter((m) => m.agentName === 'System Prompt')).toHaveLength(1)
    expect(msgs.filter((m) => m.agentName === 'Tools')).toHaveLength(1)
    // The System Prompt row carries the FIRST request's system prompt.
    const sysRows = msgs.filter((m) => m.agentName === 'System Prompt')
    expect(sysRows[0]!.blocks[0]!.collapsedText).toBe('sys-A')
    // The System Prompt row appears before the first user message.
    const firstIdx = msgs.indexOf(sysRows[0]!)
    const userIdx = msgs.findIndex((m) => m.agentName === 'You')
    expect(firstIdx).toBeLessThan(userIdx)
  })

  it('renders System Prompt and Tools rows BEFORE the first user message (preamble entry)', () => {
    // The backend records a preamble EKRequest entry (convLen=0, full
    // envelope, no messages) before the first user message entry so the
    // System Prompt and Tools rows appear above the first message, not
    // interleaved with it. The preamble entry has an empty messages array
    // (convLen=0), so the frontend renders only the System + Tools rows
    // from it — no user message row.
    const tools = [{ name: 'shell', description: 'sh', input_schema: {} }]
    const entries: TranscriptEntry[] = [
      // Preamble: full envelope, no messages.
      makeEntry({
        id: 'pre',
        direction: 'request',
        payload: JSON.stringify({ system: 'sys', tools, messages: [] }),
        raw: '{}',
      }),
      // First user message: no envelope (unchanged), one user message.
      makeEntry({
        id: 'u1',
        direction: 'request',
        payload: JSON.stringify({ messages: [{ role: 'user', content: [{ type: 'text', text: 'hello' }] }] }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    // System Prompt and Tools rows exist.
    const sysIdx = msgs.findIndex((m) => m.agentName === 'System Prompt')
    const toolsIdx = msgs.findIndex((m) => m.agentName === 'Tools')
    const userIdx = msgs.findIndex((m) => m.agentName === 'You')
    expect(sysIdx).toBeGreaterThanOrEqual(0)
    expect(toolsIdx).toBeGreaterThanOrEqual(0)
    expect(userIdx).toBeGreaterThanOrEqual(0)
    // System Prompt and Tools appear BEFORE the first user message.
    expect(sysIdx).toBeLessThan(userIdx)
    expect(toolsIdx).toBeLessThan(userIdx)
  })

  it('omits tool defs when tools array is empty or absent', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'e1',
        direction: 'request',
        payload: JSON.stringify({ messages: [{ role: 'user', content: [{ type: 'text', text: 'hi' }] }] }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    expect(msgs.find((m) => m.agentName === 'System Prompt')).toBeUndefined()
    expect(msgs.find((m) => m.agentName === 'Tools')).toBeUndefined()
  })

  it('emits a text block for a plain user message', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'u1',
        direction: 'request',
        payload: JSON.stringify({
          messages: [{ role: 'user', content: [{ type: 'text', text: 'hi there' }] }],
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    const userRow = msgs.find((m) => m.agentName === 'You')
    expect(userRow).toBeTruthy()
    expect(userRow!.blocks[0]!.text).toBe('hi there')
  })

  it('surfaces the originating channel in the user-message source label', () => {
    // A user message sent from a channel (e.g. Telegram) carries the
    // channel label as a top-level `channel` field on the TranscriptEntry
    // (stamped into the request entry's erMeta by runTurn's requestMeta).
    // transcriptToMessages should render the source label as
    // "You · <channel>" so the user can tell where the message came from.
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'u-tg',
        direction: 'request',
        channel: 'telegram',
        userId: '12345',
        payload: JSON.stringify({
          messages: [{ role: 'user', content: [{ type: 'text', text: 'hi from telegram' }] }],
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    const userRow = msgs.find((m) => m.agentName === 'You · telegram:12345')
    expect(userRow).toBeTruthy()
    expect(userRow!.blocks[0]!.text).toBe('hi from telegram')
  })

  it('renders only the channel when the entry has no user id', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'u-tg2',
        direction: 'request',
        channel: 'telegram',
        payload: JSON.stringify({
          messages: [{ role: 'user', content: [{ type: 'text', text: 'no id' }] }],
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    expect(msgs.find((m) => m.agentName === 'You · telegram')).toBeTruthy()
  })

  it('carries the verbatim raw json through to the row', () => {
    const raw = '{"_te_id":"e1","_te_payload":"abc"}'
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'u1',
        direction: 'request',
        payload: JSON.stringify({
          messages: [{ role: 'user', content: [{ type: 'text', text: 'hi' }] }],
        }),
        raw,
      }),
    ]
    const msgs = transcriptToMessages(entries)
    const userRow = msgs.find((m) => m.agentName === 'You')
    expect(userRow).toBeTruthy()
    // rawJson is now a lazy provider function — call it to get the value.
    const rj = userRow!.rawJson
    expect(typeof rj === 'function' ? rj() : rj).toBe(raw)
    expect(userRow!.entryId).toBe('u1')
  })

  it('flags streaming on response rows when the entry is streaming', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'r1',
        direction: 'response',
        model: 'claude-sonnet-4-20250514',
        streaming: true,
        payload: JSON.stringify({
          content: [{ type: 'text', text: 'partial' }],
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    expect(msgs[0]!.streaming).toBe(true)
  })

  it('matches tool calls with tool_results that appear in response entries (two-file reconstruct path)', () => {
    // In the two-file format, tool_results appear in the NEXT response entry's
    // reconstructed content (concatMap of assistant + result messages), not in
    // a separate request entry. This test verifies buildToolResultIndex scans
    // response entries too.
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'e1',
        direction: 'request',
        payload: JSON.stringify({
          messages: [{ role: 'user', content: [{ type: 'text', text: 'list files' }] }],
        }),
        raw: '{}',
      }),
      makeEntry({
        id: 'e2',
        direction: 'response',
        model: 'claude-sonnet-4-20250514',
        payload: JSON.stringify({
          content: [{ type: 'tool_use', id: 'tool-1', name: 'shell', input: { command: 'ls' } }],
        }),
        raw: '{}',
      }),
      // The next response entry's reconstructed content includes BOTH the
      // prior assistant's tool_use AND the user's tool_result (concatMap).
      makeEntry({
        id: 'e3',
        direction: 'response',
        model: 'claude-sonnet-4-20250514',
        payload: JSON.stringify({
          content: [
            { type: 'tool_use', id: 'tool-1', name: 'shell', input: { command: 'ls' } },
            { type: 'tool_result', tool_use_id: 'tool-1', content: [{ type: 'text', text: 'file_a.txt' }], is_error: false },
          ],
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    // The assistant row from e2 should have its tool call matched with the
    // tool_result from e3.
    const asst = msgs.find((m) => m.agentName === 'claude-sonnet-4-20250514')!
    expect(asst).toBeTruthy()
    const tcBlock = asst.blocks.find((b) => b.toolCall !== undefined)
    expect(tcBlock).toBeTruthy()
    expect(tcBlock!.toolCall!.result).toBe('file_a.txt')
    expect(tcBlock!.toolCall!.resultIsError).toBe(false)
  })

  it('parses exit code from tool result text and sets exitCode on ToolCallInfo', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'e1',
        direction: 'request',
        payload: JSON.stringify({
          messages: [{ role: 'user', content: [{ type: 'text', text: 'run cmd' }] }],
        }),
        raw: '{}',
      }),
      makeEntry({
        id: 'e2',
        direction: 'response',
        model: 'claude-sonnet-4-20250514',
        payload: JSON.stringify({
          content: [{ type: 'tool_use', id: 'tool-1', name: 'shell', input: { command: 'false' } }],
        }),
        raw: '{}',
      }),
      makeEntry({
        id: 'e3',
        direction: 'response',
        model: 'claude-sonnet-4-20250514',
        payload: JSON.stringify({
          content: [
            { type: 'tool_use', id: 'tool-1', name: 'shell', input: { command: 'false' } },
            { type: 'tool_result', tool_use_id: 'tool-1', content: [{ type: 'text', text: 'error output\n[exit code: 1]' }], is_error: false },
          ],
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    const asst = msgs.find((m) => m.agentName === 'claude-sonnet-4-20250514')!
    const tcBlock = asst.blocks.find((b) => b.toolCall !== undefined)!
    expect(tcBlock.toolCall!.exitCode).toBe(1)
    expect(tcBlock.toolCall!.result).toContain('[exit code: 1]')
  })

  it('matches tool calls with unique ids across multiple responses (no id collision)', () => {
    // Simulates the Ollama fix: each response gets globally unique tool_call
    // ids (call_0, call_1, ...) instead of restarting at call_0 each turn.
    // Without unique ids, the tool_result for call_0 in turn 2 would
    // overwrite the tool_result for call_0 in turn 1.
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'e1',
        direction: 'request',
        payload: JSON.stringify({
          messages: [{ role: 'user', content: [{ type: 'text', text: 'list files' }] }],
        }),
        raw: '{}',
      }),
      makeEntry({
        id: 'e2',
        direction: 'response',
        model: 'ollama',
        payload: JSON.stringify({
          content: [{ type: 'tool_use', id: 'call_0', name: 'shell', input: { command: 'ls' } }],
        }),
        raw: '{}',
      }),
      makeEntry({
        id: 'e3',
        direction: 'response',
        model: 'ollama',
        payload: JSON.stringify({
          content: [
            { type: 'tool_use', id: 'call_0', name: 'shell', input: { command: 'ls' } },
            { type: 'tool_result', tool_use_id: 'call_0', content: [{ type: 'text', text: 'file_a.txt' }], is_error: false },
          ],
        }),
        raw: '{}',
      }),
      makeEntry({
        id: 'e4',
        direction: 'response',
        model: 'ollama',
        payload: JSON.stringify({
          content: [{ type: 'tool_use', id: 'call_1', name: 'shell', input: { command: 'uname' } }],
        }),
        raw: '{}',
      }),
      makeEntry({
        id: 'e5',
        direction: 'response',
        model: 'ollama',
        payload: JSON.stringify({
          content: [
            { type: 'tool_use', id: 'call_1', name: 'shell', input: { command: 'uname' } },
            { type: 'tool_result', tool_use_id: 'call_1', content: [{ type: 'text', text: 'Linux' }], is_error: false },
          ],
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    // Find the tool call blocks for call_0 and call_1 across all messages.
    // With unique ids, call_0's result should be 'file_a.txt' and call_1's
    // result should be 'Linux' — no collision.
    const allToolCalls = msgs.flatMap((m) => m.blocks).filter((b) => b.toolCall !== undefined) as Array<{ toolCall: ToolCallInfo }>
    const call0 = allToolCalls.find((b) => b.toolCall.id === 'call_0')!
    const call1 = allToolCalls.find((b) => b.toolCall.id === 'call_1')!
    expect(call0).toBeTruthy()
    expect(call1).toBeTruthy()
    expect(call0.toolCall.result).toBe('file_a.txt')
    expect(call1.toolCall.result).toBe('Linux')
  })

  it('renders a SKILL_LOAD harness result entry as a collapsible tool-call box', () => {
    // The backend's recordSkillLoadResult records a second EKHarness entry
    // after SKILL_LOAD runs, carrying op.name + input + result (with the
    // skill body) in the payload. transcriptToMessages should synthesize a
    // ToolCallBlock-shaped message from it so the frontend renders the
    // skill body in a collapsible box (collapsed by default showing
    // "SKILL_LOAD" + the skill id; expanded shows the body).
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'skillload-1',
        direction: 'request',
        payload: JSON.stringify({
          messages: [],
          harness: null,
          op: { name: 'SKILL_LOAD' },
          input: { id: 'greet' },
          result: { id: 'greet', description: 'greeting skill', body: 'say hello warmly' },
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    // One message with one toolCall block.
    expect(msgs.length).toBe(1)
    const tcBlock = msgs[0]!.blocks.find((b) => b.toolCall !== undefined)
    expect(tcBlock).toBeTruthy()
    expect(tcBlock!.toolCall!.name).toBe('SKILL_LOAD')
    expect(tcBlock!.toolCall!.input).toEqual({ id: 'greet' })
    expect(tcBlock!.toolCall!.result).toBe('say hello warmly')
    expect(tcBlock!.toolCall!.resultIsError).toBe(false)
    // No channel in the payload → the source label is just "Skill".
    expect(msgs[0]!.agentName).toBe('Skill')
  })

  it('surfaces the originating channel in the SKILL_LOAD source label', () => {
    // When a skill is loaded from a channel (e.g. Telegram), the backend
    // stamps the channel label into the entry's erMeta under "channel",
    // shipped as a top-level `channel` field on the TranscriptEntry.
    // transcriptToMessages should render the source label as
    // "Skill · <channel>" so the user can tell how/why the skill was loaded.
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'skillload-tg',
        direction: 'request',
        channel: 'telegram',
        payload: JSON.stringify({
          messages: [],
          harness: null,
          op: { name: 'SKILL_LOAD' },
          input: { id: 'start' },
          result: { id: 'start', description: 'start skill', body: 'body text' },
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    expect(msgs.length).toBe(1)
    expect(msgs[0]!.agentName).toBe('Skill · telegram')
  })

  it('renders a SETUP_REPO harness result entry (failed clone) as a tool-call box marked as error', () => {
    // A failed clone (e.g. git@ SSH auth failure) is recorded by the
    // backend's recordSetupRepoResult. transcriptToMessages should
    // synthesize a ToolCallBlock so the failure is visible in the chat
    // (not silent), with resultIsError=true so it renders as an error.
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'setuprepo-fail',
        direction: 'request',
        payload: JSON.stringify({
          messages: [],
          harness: null,
          op: { name: 'SETUP_REPO' },
          input: { url: 'git@github.com:foo/bar.git' },
          result: { status: 'failed', target: '' },
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    expect(msgs.length).toBe(1)
    const tcBlock = msgs[0]!.blocks.find((b) => b.toolCall !== undefined)
    expect(tcBlock).toBeTruthy()
    expect(tcBlock!.toolCall!.name).toBe('SETUP_REPO')
    expect(tcBlock!.toolCall!.input).toEqual({ url: 'git@github.com:foo/bar.git' })
    expect(tcBlock!.toolCall!.result).toBe('Clone failed')
    expect(tcBlock!.toolCall!.resultIsError).toBe(true)
    expect(msgs[0]!.agentName).toBe('Repo')
  })

  it('renders a SETUP_REPO harness result entry (successful clone) as a tool-call box', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'setuprepo-ok',
        direction: 'request',
        channel: 'web',
        payload: JSON.stringify({
          messages: [],
          harness: null,
          op: { name: 'SETUP_REPO' },
          input: { url: 'https://github.com/foo/bar.git' },
          result: { status: 'cloned', target: 'bar' },
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    expect(msgs.length).toBe(1)
    const tcBlock = msgs[0]!.blocks.find((b) => b.toolCall !== undefined)
    expect(tcBlock).toBeTruthy()
    expect(tcBlock!.toolCall!.name).toBe('SETUP_REPO')
    expect(tcBlock!.toolCall!.result).toBe('Cloned into bar')
    expect(tcBlock!.toolCall!.resultIsError).toBe(false)
    expect(msgs[0]!.agentName).toBe('Repo · web')
  })

  it('names the branch in a branch-aware clone summary (branch from input)', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'setuprepo-branch',
        direction: 'request',
        channel: 'web',
        payload: JSON.stringify({
          messages: [],
          harness: null,
          op: { name: 'SETUP_REPO' },
          input: { url: 'https://github.com/foo/bar.git', branch: 'dev' },
          result: { status: 'cloned', target: 'bar' },
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    const tcBlock = msgs[0]!.blocks.find((b) => b.toolCall !== undefined)
    expect(tcBlock!.toolCall!.result).toBe('Cloned into bar (branch dev)')
  })

  it('renders a branch switch as a non-error summary naming the branch', () => {
    const entries: TranscriptEntry[] = [
      makeEntry({
        id: 'setuprepo-switch',
        direction: 'request',
        channel: 'web',
        payload: JSON.stringify({
          messages: [],
          harness: null,
          op: { name: 'SETUP_REPO' },
          input: { url: 'https://github.com/foo/bar.git', branch: 'dev' },
          result: { status: 'switched', target: 'bar' },
        }),
        raw: '{}',
      }),
    ]
    const msgs = transcriptToMessages(entries)
    const tcBlock = msgs[0]!.blocks.find((b) => b.toolCall !== undefined)
    expect(tcBlock!.toolCall!.result).toBe('Switched to dev — bar')
    expect(tcBlock!.toolCall!.resultIsError).toBe(false)
    expect(msgs[0]!.agentStatus).toBe('completed')
  })
})

// ── ChatArea rendering ──────────────────────────────────────────────────────

describe('ChatArea', () => {
  it('renders a 3-message transcript (user / assistant-with-tool-call / system)', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        agentName: 'System Prompt',
        agentStatus: 'idle',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ id: 'b1', collapsedText: 'You are a helpful assistant.' }],
      },
      {
        id: 'm2',
        entryId: 'e1',
        agentName: 'You',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:01',
        blocks: [{ id: 'b2', text: 'Hello, please list files.' }],
        rawJson: '{"_te_id":"e1"}',
      },
      {
        id: 'm3',
        entryId: 'e2',
        agentName: 'claude-sonnet-4-20250514',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:02',
        blocks: [
          { id: 'b3', text: 'Let me list the files.' },
          {
            id: 'b4',
            toolCall: {
              id: 'tool-1',
              name: 'shell',
              input: { command: 'ls' },
              result: 'file_a.txt',
              resultIsError: false,
            },
          },
        ],
        rawJson: '{"_te_id":"e2"}',
      },
    ]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
      />,
    )
    expect(screen.getByText('Hello, please list files.')).toBeTruthy()
    expect(screen.getByText('Let me list the files.')).toBeTruthy()
    // The tool call name appears in the collapsed header.
    expect(screen.getByText('shell')).toBeTruthy()
    // System row collapses by default but is present in the DOM.
    expect(document.querySelector('.addressable-block')).toBeTruthy()
  })

  it('surfaces the repo branch inline in the tool-call header (toolCallSummary)', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        entryId: 'e1',
        agentName: 'Repo · web',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{
          id: 'b1',
          toolCall: {
            id: 'setuprepo-branch-header',
            name: 'SETUP_REPO',
            input: { url: 'https://github.com/foo/bar.git', branch: 'dev' },
            result: 'Cloned into bar (branch dev)',
            resultIsError: false,
          },
        }],
        rawJson: '{}',
      },
    ]
    render(<ChatArea selectedAgent={makeAgent()} messages={messages} />)
    // The header names the primary arg AND the branch qualifier, so the
    // branch is visible without expanding the raw input JSON.
    expect(screen.getByText('https://github.com/foo/bar.git (branch: dev)')).toBeTruthy()
  })

  it('leaves the header unchanged for a tool call without a branch', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        entryId: 'e1',
        agentName: 'Repo · web',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{
          id: 'b1',
          toolCall: {
            id: 'setuprepo-nobranch-header',
            name: 'SETUP_REPO',
            input: { url: 'https://github.com/foo/bar.git' },
            result: 'Cloned into bar',
            resultIsError: false,
          },
        }],
        rawJson: '{}',
      },
    ]
    render(<ChatArea selectedAgent={makeAgent()} messages={messages} />)
    expect(screen.getByText('https://github.com/foo/bar.git')).toBeTruthy()
  })

  it('shows an "exit 0" pill for a tool call with exit code 0', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        entryId: 'e1',
        agentName: 'claude-sonnet-4-20250514',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{
          id: 'b1',
          toolCall: {
            id: 'tool-1',
            name: 'shell',
            input: { command: 'ls' },
            result: 'file_a.txt\n[exit code: 0]',
            resultIsError: false,
            exitCode: 0,
          },
        }],
        rawJson: '{}',
      },
    ]
    render(<ChatArea selectedAgent={makeAgent()} messages={messages} />)
    expect(screen.getByText('exit 0')).toBeTruthy()
  })

  it('shows an "exit N" error pill for a tool call with non-zero exit code', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        entryId: 'e1',
        agentName: 'claude-sonnet-4-20250514',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{
          id: 'b1',
          toolCall: {
            id: 'tool-1',
            name: 'shell',
            input: { command: 'false' },
            result: 'error output\n[exit code: 1]',
            resultIsError: false,
            exitCode: 1,
          },
        }],
        rawJson: '{}',
      },
    ]
    render(<ChatArea selectedAgent={makeAgent()} messages={messages} />)
    expect(screen.getByText('exit 1')).toBeTruthy()
  })

  it('branch-from-here on a user row triggers the composer callback with the entry id', () => {
    const onBranch = vi.fn()
    const messages: Message[] = [
      {
        id: 'm1',
        entryId: 'e1',
        convLen: 5,
        agentName: 'You',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ id: 'b1', text: 'branch me' }],
        rawJson: '{}',
      },
    ]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        onBranch={onBranch}
      />,
    )
    const branchBtn = screen.getByLabelText('branch session from here')
    fireEvent.click(branchBtn)
    // The callback carries the CONVERSATION ANCHOR, never the row's entryId:
    // the entry id is a render index, and the backend needs a position in
    // conversation.jsonl.
    expect(onBranch).toHaveBeenCalledWith(5)
  })

  it('renders NO branch button on a row without convLen (no anchor)', () => {
    const onBranch = vi.fn()
    const messages: Message[] = [
      {
        id: 'm1',
        entryId: 'e1',
        // convLen deliberately absent: legacy transcript rows, or
        // synthesized rows with no conversation position.
        agentName: 'You',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ id: 'b1', text: 'cannot branch here' }],
        rawJson: '{}',
      },
    ]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        onBranch={onBranch}
      />,
    )
    expect(screen.queryByLabelText('branch session from here')).toBeNull()
  })

  it('raw JSON modal toggles open/closed', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        entryId: 'e1',
        agentName: 'You',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ id: 'b1', text: 'open the json modal' }],
        rawJson: '{"hello":"world"}',
      },
    ]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
      />,
    )
    // Modal not present initially.
    expect(screen.queryByTestId('raw-json-modal')).toBeNull()
    // Click the "View raw JSON (message)" button.
    fireEvent.click(screen.getByLabelText('View raw JSON (message)'))
    expect(screen.getByTestId('raw-json-modal')).toBeTruthy()
    expect(screen.getByTestId('raw-json-backdrop')).toBeTruthy()
    // Close via the close button.
    fireEvent.click(screen.getByLabelText('Close raw JSON view'))
    expect(screen.queryByTestId('raw-json-modal')).toBeNull()
  })

  it('System row with rawJson shows the "View raw JSON" button and opens the modal', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        agentName: 'System Prompt',
        agentStatus: 'idle',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ id: 'b1', collapsedText: 'You are a helpful assistant.' }],
        rawJson: '{"system":"You are a helpful assistant.","tools":[{"name":"shell","input_schema":{}}]}',
      },
    ]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
      />,
    )
    // The "View raw JSON (message)" button is present on the System row.
    expect(screen.getByLabelText('View raw JSON (message)')).toBeTruthy()
    // Open the modal and verify the raw JSON (with input_schema) is shown.
    fireEvent.click(screen.getByLabelText('View raw JSON (message)'))
    expect(screen.getByTestId('raw-json-modal')).toBeTruthy()
    // Top-level keys are visible; nested fields are collapsed by default.
    expect(screen.getByText('"system"')).toBeTruthy()
    expect(screen.getByText('"tools"')).toBeTruthy()
  })

  it('slash bubble renders transiently with the "command output — not saved" label', () => {
    const messages: Message[] = [
      {
        id: 'slash-1',
        agentName: 'Seal',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        slashBubble: true,
        blocks: [{ id: 'b1', text: '/help output here' }],
      },
    ]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
      />,
    )
    expect(screen.getByTestId('slash-bubble')).toBeTruthy()
    // The em-dash in the source is rendered as the HTML entity &mdash; in the
    // markup; match against the visible text.
    expect(screen.getByText(/command output/)).toBeTruthy()
    expect(screen.getByText(/not saved/)).toBeTruthy()
  })

  it('per-session model dropdown change calls the provided onModelChange', () => {
    const onModelChange = vi.fn()
    const messages: Message[] = [
      {
        id: 'm1',
        entryId: 'e1',
        agentName: 'You',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ id: 'b1', text: 'hi' }],
        rawJson: '{}',
      },
    ]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        currentModel="claude-sonnet-4-20250514"
        availableModels={['claude-sonnet-4-20250514', 'claude-opus-4-20250514']}
        onModelChange={onModelChange}
      />,
    )
    const select = screen.getByLabelText('session model')
    expect(select).toBeTruthy()
    fireEvent.change(select, { target: { value: 'claude-opus-4-20250514' } })
    expect(onModelChange).toHaveBeenCalledWith('claude-opus-4-20250514')
  })

  it('in-place description edit calls setSessionDescription', () => {
    const onSetDescription = vi.fn()
    const session = makeSession({ id: 's1', description: 'Old title' })
    const messages: Message[] = [
      {
        id: 'm1',
        entryId: 'e1',
        agentName: 'You',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ id: 'b1', text: 'hi' }],
        rawJson: '{}',
      },
    ]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={session}
        onSetDescription={onSetDescription}
        messages={messages}
      />,
    )
    // Click the title to enter edit mode.
    fireEvent.click(screen.getByTitle('Click to set a session title'))
    const input = screen.getByLabelText('Session title') as HTMLInputElement
    expect(input.value).toBe('Old title')
    // Type a new title + commit with Enter.
    fireEvent.change(input, { target: { value: 'New title' } })
    fireEvent.keyDown(input, { key: 'Enter', preventDefault: () => {} })
    expect(onSetDescription).toHaveBeenCalledWith('s1', 'New title')
  })

  it('TypingIndicator renders when a message isGenerating or streaming', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        entryId: 'e1',
        agentName: 'claude-sonnet-4-20250514',
        agentStatus: 'thinking',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ id: 'b1', text: 'thinking…' }],
        isGenerating: true,
        streaming: true,
      },
    ]
    const { container } = render(
      <ChatArea
        selectedAgent={makeAgent({ status: 'thinking' })}
        messages={messages}
      />,
    )
    // The typing indicator renders three .typing-dot elements.
    const dots = container.querySelectorAll('.typing-dot')
    expect(dots.length).toBe(3)
  })

  describe('OpenWorkdirLink', () => {
    const WORKDIR = '/home/user/.seal/cache/workdirs/s1'

    /** Stub /api/sessions/:id/workdir to answer with `path` (or 404 when
     *  `path` is null), and restore on the way out. */
    function stubWorkdirFetch(path: string | null) {
      const origFetch = global.fetch
      global.fetch = vi.fn(async (url: string) => (
        typeof url === 'string' && url.includes('/workdir')
          ? { ok: path !== null, json: async () => (path === null ? null : { path }) } as Response
          : { ok: true, json: async () => null } as Response
      )) as unknown as typeof global.fetch
      return () => { global.fetch = origFetch }
    }

    /** Render a ChatArea with one user message so the transcript header (which
     *  carries the workdir control) is present. */
    function renderWithSession() {
      const messages: Message[] = [
        { id: 'm1', agentName: 'You', agentStatus: 'completed', timestamp: '2024-06-01 12:00:00', blocks: [{ id: 'b1', text: 'hi' }] },
      ]
      return render(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={messages}
        />,
      )
    }

    it('renders an <a> whose href targets the workdir in Files, opened in a new tab', async () => {
      const restore = stubWorkdirFetch(WORKDIR)
      // A real anchor with target=_blank is what gives the browser a URL to
      // show; the SPA must NOT navigate the current tab.
      const pushSpy = vi.spyOn(window.history, 'pushState')
      try {
        renderWithSession()
        const link = await screen.findByLabelText('Open session workdir in Files')
        expect(link.tagName).toBe('A')
        const href = link.getAttribute('href') ?? ''
        expect(href.startsWith('/files?path=')).toBe(true)
        expect(href).toContain(encodeURIComponent(WORKDIR))
        expect(link.getAttribute('target')).toBe('_blank')
        expect(link.getAttribute('rel')).toContain('noopener')
        expect(link.getAttribute('rel')).toContain('noreferrer')
        // The current tab keeps its URL: the new tab does the navigating.
        expect(pushSpy).not.toHaveBeenCalled()
      } finally {
        pushSpy.mockRestore()
        restore()
      }
    })

    it('has no href when the workdir cannot be resolved', async () => {
      const restore = stubWorkdirFetch(null)
      try {
        renderWithSession()
        // An unresolvable workdir leaves the control href-less, so there is no
        // stale/blank URL to preview and nothing to open.
        const link = await screen.findByLabelText('Could not resolve workdir')
        expect(link.tagName).toBe('A')
        expect(link.getAttribute('href')).toBeNull()
      } finally {
        restore()
      }
    })

    it('resolves the workdir for the selected session only', async () => {
      const restore = stubWorkdirFetch(WORKDIR)
      try {
        const { rerender } = renderWithSession()
        const link = await screen.findByLabelText('Open session workdir in Files')
        expect(link.getAttribute('href')).toContain(encodeURIComponent(WORKDIR))

        // Switching sessions must not leave the previous session's href in
        // place: the link would open the wrong directory.
        global.fetch = vi.fn(async (url: string) => (
          typeof url === 'string' && url.includes('/workdir')
            ? { ok: true, json: async () => ({ path: '/home/user/.seal/cache/workdirs/s2' }) } as Response
            : { ok: true, json: async () => null } as Response
        )) as unknown as typeof global.fetch
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's2' })}
            messages={[
              { id: 'm1', agentName: 'You', agentStatus: 'completed', timestamp: '2024-06-01 12:00:00', blocks: [{ id: 'b1', text: 'hi' }] },
            ]}
          />,
        )
        await waitFor(() => {
          const href = screen.getByLabelText('Open session workdir in Files').getAttribute('href') ?? ''
          expect(href).toContain(encodeURIComponent('/home/user/.seal/cache/workdirs/s2'))
        })
      } finally {
        restore()
      }
    })
  })

  it('renders the BottomBar with the supplied token stats', () => {
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[]}
        tokensUsed={5000}
        contextWindow={200000}
        sessionStart="2024-01-01T00:00:00Z"
      />,
    )
    // BottomBar shows the token count and the percentage.
    expect(screen.getByText(/5k/)).toBeTruthy()
    expect(screen.getByText(/200k/)).toBeTruthy()
  })

  it('renders a collapsed System row and a separate collapsed Tools row, both expandable', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        agentName: 'System Prompt',
        agentStatus: 'idle',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{
          id: 'b1',
          collapsedText: 'You are a helpful assistant.',
        }],
      },
      {
        id: 'm2',
        agentName: 'Tools',
        agentStatus: 'idle',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{
          id: 'b2',
          toolDefs: {
            count: 2,
            names: ['shell', 'read'],
            descriptions: ['sh', 'rd'],
            json: JSON.stringify([
              { name: 'shell', description: 'sh', input_schema: {} },
              { name: 'read', description: 'rd', input_schema: {} },
            ], null, 2),
          },
        }],
      },
    ]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
      />,
    )
    // System row collapsed preview.
    expect(screen.getByText(/helpful assistant/)).toBeTruthy()
    // Tools row collapsed header shows the tool count + names.
    expect(screen.getByText(/2 tools: shell, read/)).toBeTruthy()
    // The full JSON is NOT visible while collapsed.
    expect(screen.queryByText('"input_schema"')).toBeNull()
    // Click the Tools row to expand it.
    fireEvent.click(screen.getByText(/2 tools/))
    // Now the tools JSON renders inside a <pre> with the tool definitions.
    const presAfter = document.querySelectorAll('pre')
    const toolsPre = Array.from(presAfter).find(p => p.textContent?.includes('"input_schema"'))
    expect(toolsPre).toBeTruthy()
    expect(toolsPre!.textContent).toContain('"input_schema"')
    expect(toolsPre!.textContent).toContain('"shell"')
  })

  it('renders the empty-state message when there are no messages and no setup props', () => {
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[]}
      />,
    )
    expect(screen.getByText(/No messages yet/)).toBeTruthy()
  })

  it('does NOT render any reference product name', () => {
    const { container } = render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[]}
      />,
    )
    expect(container.textContent).not.toMatch(/pureclaw/i)
  })
})

// ── providerFromRuntime ─────────────────────────────────────────────────────

describe('providerFromRuntime', () => {
  it('extracts the provider from a "session:<provider>" runtime string', () => {
    expect(providerFromRuntime('session:anthropic')).toBe('anthropic')
    expect(providerFromRuntime('session:openai')).toBe('openai')
  })
  it('returns null for a runtime string not in the expected shape', () => {
    expect(providerFromRuntime('harness')).toBeNull()
    expect(providerFromRuntime(undefined)).toBeNull()
  })
})

describe('SessionSetup Agent dropdown', () => {
  // SessionSetup renders when messages=[] and onSend/agents/onAgentChange/
  // onCustomPromptFile are all provided (the "new session, pick an agent" view).
  function renderSessionSetup(agents: { name: string; isDefault: boolean; displayName?: string }[]) {
    return render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[]}
        onSend={() => {}}
        agents={agents}
        onAgentChange={() => {}}
        onCustomPromptFile={() => {}}
      />,
    )
  }

  it('renders repo-local agent displayNames when present (agents-md → "Project (agents.md)")', () => {
    renderSessionSetup([
      { name: 'vtag--agents-md', isDefault: true, displayName: 'vtag/Project (agents.md)' },
      { name: 'vtag--foo-agent', isDefault: false, displayName: 'vtag/Foo Agent' },
    ])
    // The dropdown renders displayName for the label; the synthetic prefixed
    // id never leaks to the UI.
    expect(screen.getByText('vtag/Project (agents.md) (default)')).toBeTruthy()
    expect(screen.getByText('vtag/Foo Agent')).toBeTruthy()
    expect(screen.queryByText('vtag--agents-md')).toBeNull()
  })

  it('falls back to name when displayName is absent', () => {
    renderSessionSetup([{ name: 'bare-agent', isDefault: false }])
    expect(screen.getByText('bare-agent')).toBeTruthy()
  })

  it('marks the isDefault entry with "(default)" in the label', () => {
    renderSessionSetup([
      { name: 'a', isDefault: false },
      { name: 'b', isDefault: true },
    ])
    expect(screen.getByText('b (default)')).toBeTruthy()
    expect(screen.getByText('a')).toBeTruthy()
  })
})

describe('SessionSetup "Add Seal Harness front matter" toggle', () => {
  // The toggle lives on the empty-session form: it decides whether the
  // harness appends its own front matter (static guidance, the seal-usage
  // skill, the codegraph skill, the skills/agents catalogs) to the selected
  // agent's prompt.
  function renderToggle(
    overrides: {
      sealFrontMatter?: boolean
      onSealFrontMatterChange?: (enabled: boolean) => void
    } = {},
  ) {
    const onSealFrontMatterChange = overrides.onSealFrontMatterChange ?? (() => {})
    return render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[]}
        onSend={() => {}}
        agents={[{ name: 'zoe', isDefault: true }]}
        onAgentChange={() => {}}
        onCustomPromptFile={() => {}}
        sealFrontMatter={overrides.sealFrontMatter ?? true}
        onSealFrontMatterChange={onSealFrontMatterChange}
      />,
    )
  }

  it('renders the toggle labelled "Add Seal Harness front matter"', () => {
    renderToggle()
    expect(screen.getByLabelText('Add Seal Harness front matter')).toBeTruthy()
  })

  it('defaults to ON (checked) when the prop is true', () => {
    renderToggle({ sealFrontMatter: true })
    const box = screen.getByLabelText('Add Seal Harness front matter') as HTMLInputElement
    expect(box.checked).toBe(true)
  })

  it('defaults to ON (checked) when the prop is omitted', () => {
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[]}
        onSend={() => {}}
        agents={[{ name: 'zoe', isDefault: true }]}
        onAgentChange={() => {}}
        onCustomPromptFile={() => {}}
      />,
    )
    const box = screen.getByLabelText('Add Seal Harness front matter') as HTMLInputElement
    expect(box.checked).toBe(true)
  })

  it('is unchecked when the front matter is off', () => {
    renderToggle({ sealFrontMatter: false })
    const box = screen.getByLabelText('Add Seal Harness front matter') as HTMLInputElement
    expect(box.checked).toBe(false)
  })

  it('reports turning the toggle off to the parent', () => {
    const onChange = vi.fn()
    renderToggle({ sealFrontMatter: true, onSealFrontMatterChange: onChange })
    const box = screen.getByLabelText('Add Seal Harness front matter') as HTMLInputElement
    fireEvent.click(box)
    expect(onChange).toHaveBeenCalledWith(false)
  })

  it('reports turning the toggle on to the parent', () => {
    const onChange = vi.fn()
    renderToggle({ sealFrontMatter: false, onSealFrontMatterChange: onChange })
    const box = screen.getByLabelText('Add Seal Harness front matter') as HTMLInputElement
    fireEvent.click(box)
    expect(onChange).toHaveBeenCalledWith(true)
  })
})

// ── SHOW_HUMAN rendering ──────────────────────────────────────────────────

describe('ShowHumanMessage', () => {
  function makeShowHumanMessage(message: string, overrides: Partial<Message> = {}): Message {
    return {
      id: 'm1',
      entryId: 'e1',
      agentName: 'Seal',
      agentStatus: 'completed',
      timestamp: '2024-06-01 12:00:00',
      blocks: [{
        id: 'b1',
        toolCall: {
          id: 'tool-1',
          name: 'SHOW_HUMAN',
          input: { message },
        },
      }],
      rawJson: '{}',
      ...overrides,
    }
  }

  it('renders the SHOW_HUMAN message text in the tool-call header', () => {
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[makeShowHumanMessage('Build completed successfully')]}
      />,
    )
    // The message text appears in the header summary
    // The message text should appear at least once (header + expanded body)
    expect(screen.getAllByText('Build completed successfully').length).toBeGreaterThanOrEqual(1)
  })

  it('renders formatted markdown in the expanded SHOW_HUMAN box', () => {
    const md = '# Build Report\n\nThe build **succeeded** with `0` errors.\n\n- Step 1\n- Step 2'
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[makeShowHumanMessage(md)]}
      />,
    )
    // The heading text should be rendered (in an h4/h5/h6 element)
    const heading = screen.getByText('Build Report')
    expect(heading.tagName.toLowerCase()).toMatch(/^h[456]$/)
    // Bold text should be in a <strong> element
    expect(screen.getByText('succeeded').tagName).toBe('STRONG')
    // Inline code should be in a <code> element
    const codeEl = document.querySelector('.show-human-message code')
    expect(codeEl).toBeTruthy()
    expect(codeEl!.textContent).toBe('0')
    // List items should be present
    expect(screen.getByText('Step 1')).toBeTruthy()
    expect(screen.getByText('Step 2')).toBeTruthy()
  })

  it('does not show raw JSON Input section for SHOW_HUMAN', () => {
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[makeShowHumanMessage('hello world')]}
      />,
    )
    // The "Input" label (shown for raw JSON in normal tool calls) should NOT appear
    expect(screen.queryByText('Input')).toBeNull()
  })
})

// ── AskHumanForm (W8) ─────────────────────────────────────────────────────

describe('AskHumanForm', () => {
  function makeAskMessage(opts: { label: string; description?: string }[], overrides: Partial<Message> = {}): Message {
    return {
      id: 'm1',
      entryId: 'e1',
      agentName: 'Seal',
      agentStatus: 'completed',
      timestamp: '2024-06-01 12:00:00',
      blocks: [{
        id: 'b1',
        toolCall: {
          id: 'tool-1',
          name: 'ASK_HUMAN',
          input: { question: 'which branch?', options: opts },
        },
      }],
      rawJson: '{}',
      ...overrides,
    }
  }

  function makePendingQuestion(opts: { label: string; description?: string }[], overrides: Partial<{ id: string; question: string; createdAt: string; options: { label: string; description?: string }[] }> = {}): {
    id: string; question: string; createdAt: string; options: { label: string; description?: string }[]
  } {
    return {
      id: 'q1',
      question: 'which branch?',
      createdAt: new Date().toISOString(),
      options: opts,
      ...overrides,
    }
  }

  it('renders one button per option + the Other textarea', () => {
    const messages = [makeAskMessage([
      { label: 'main', description: 'the default branch' },
      { label: 'develop', description: 'the integration branch' },
    ])]
    const pendingQuestions = [makePendingQuestion([
      { label: 'main', description: 'the default branch' },
      { label: 'develop', description: 'the integration branch' },
    ])]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={() => Promise.resolve(true)}
        onCancelQuestion={() => {}}
      />,
    )
    expect(screen.getByText('main')).toBeTruthy()
    expect(screen.getByText('develop')).toBeTruthy()
    expect(screen.getByText('the default branch')).toBeTruthy()
    expect(screen.getByPlaceholderText('Type your own answer…')).toBeTruthy()
  })

  it('clicking a stock button calls onAnswerQuestionText with the label', () => {
    const messages = [makeAskMessage([{ label: 'main', description: 'd' }])]
    const pendingQuestions = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    const onAnswerText = vi.fn(() => Promise.resolve(true))
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    fireEvent.click(screen.getByText('main'))
    expect(onAnswerText).toHaveBeenCalledWith('q1', 'main')
  })

  it('shows a submitting indicator after clicking a stock button', () => {
    const messages = [makeAskMessage([{ label: 'main', description: 'd' }])]
    const pendingQuestions = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    // Never resolves — simulates a slow/lost response
    let _resolve: ((v: boolean) => void) | undefined
    const onAnswerText = vi.fn(() => new Promise<boolean>((resolve) => { _resolve = resolve }))
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    fireEvent.click(screen.getByText('main'))
    // A submitting indicator should be visible
    expect(screen.getByTestId('ask-human-submitting')).toBeTruthy()
    // The form should still be visible (not unmounted)
    expect(screen.getByTestId('ask-human-form')).toBeTruthy()
    // Cleanup: resolve the promise so the test doesn't hang
    if (_resolve) _resolve(true)
  })

  it('marks the clicked button as selected after clicking', () => {
    const messages = [makeAskMessage([
      { label: 'main', description: 'd' },
      { label: 'develop', description: 'd2' },
    ])]
    const pendingQuestions = [makePendingQuestion([
      { label: 'main', description: 'd' },
      { label: 'develop', description: 'd2' },
    ])]
    let _resolve: ((v: boolean) => void) | undefined
    const onAnswerText = vi.fn(() => new Promise<boolean>((resolve) => { _resolve = resolve }))
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    fireEvent.click(screen.getByText('main'))
    // The clicked button should have aria-checked=true (selected state)
    const mainBtn = screen.getByText('main').closest('button')!
    expect(mainBtn.getAttribute('aria-checked')).toBe('true')
    // The other button should NOT be selected
    const devBtn = screen.getByText('develop').closest('button')!
    expect(devBtn.getAttribute('aria-checked')).toBe('false')
    if (_resolve) _resolve(true)
  })

  it('form dismisses immediately after POST resolves true, even without WS', async () => {
    const messages = [makeAskMessage([{ label: 'main', description: 'd' }])]
    const pendingQuestions = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    // Promise resolves true (accepted). The form should dismiss immediately
    // via onDismissed — no lingering "Answered" state, no timer.
    const onAnswerText = vi.fn(() => Promise.resolve(true))
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    fireEvent.click(screen.getByText('main'))
    // The form (and its container) should dismiss immediately after the
    // POST resolves — no "Answered" state, no timer, no lingering border.
    await waitFor(() => {
      expect(screen.queryByTestId('ask-human-form')).toBeNull()
    })
  })

  // Regression (session 20260921-192522-899): after the user answers an
  // ASK_HUMAN question and the real pending question is removed (WS
  // ask_resolved arrives), the AskHumanForm should disappear. But the
  // transcript's ASK_HUMAN tool call still has no result (the agent hasn't
  // produced its next response yet), so synthesizePendingQuestions creates
  // a synthetic question that keeps the form mounted — preserving the
  // submitting=true state and showing "Submitting…" indefinitely (until
  // the 15s fallback timeout fires with "No confirmation from server").
  // The fix: once the user has answered (the real question was removed),
  // don't synthesize a replacement from the same tool call.
  it('does NOT re-synthesize a pending question after the user answers (form unmounts)', async () => {
    const messages = [makeAskMessage([{ label: 'main', description: 'd' }])]
    const initialPq = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    const onAnswerText = vi.fn(() => Promise.resolve(true))
    const { rerender } = render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={initialPq}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    // Click the option — answer is accepted (promise resolves true)
    fireEvent.click(screen.getByText('main'))
    expect(onAnswerText).toHaveBeenCalledWith('q1', 'main')
    // Flush the microtask queue so the resolved promise runs
    await Promise.resolve()
    // Simulate the WS ask_resolved event removing the real pending question.
    // The transcript still has no tool_result for the ASK_HUMAN call.
    rerender(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={[]}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    // The form should be gone — no synthetic question should take over
    expect(screen.queryByTestId('ask-human-form')).toBeNull()
    expect(screen.queryByTestId('ask-human-submitting')).toBeNull()
  })

  // Regression: after the user answers an ASK_HUMAN and the agent's next
  // response arrives (giving the tool call a result), the answered-call
  // guard is cleaned up by the effectivePendingQuestions memo. If the
  // transcript then re-seeds (e.g. on harness-status:idle → refresh after
  // sending a new message) and the new messages array momentarily lacks
  // the tool_result (because the HTTP seed returned a limited window or
  // the tool_result is in a later entry not yet processed),
  // synthesizePendingQuestions would revive the old ASK_HUMAN form —
  // showing a prompt the user already answered. The guard must NOT be
  // cleaned up just because a tool call currently has a result; once a
  // tool call has been marked answered, it should stay marked.
  it('does NOT revive a previously-answered ASK_HUMAN after the result arrives and then disappears on re-seed', () => {
    // Phase 1: ASK_HUMAN with a real pending question.
    const askMsg = makeAskMessage([{ label: 'main', description: 'd' }])
    const initialPq = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    const onAnswerText = vi.fn(() => Promise.resolve(true))
    const { rerender } = render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[askMsg]}
        pendingQuestions={initialPq}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    // User answers — form is dismissed.
    fireEvent.click(screen.getByText('main'))
    // Simulate WS ask_resolved removing the real pending question.
    rerender(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[askMsg]}
        pendingQuestions={[]}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    // Phase 2: The agent's next response arrives — the ASK_HUMAN tool call
    // now has a result. The guard is cleaned up by the memo.
    const answeredMsg: Message = {
      ...askMsg,
      blocks: [{
        ...askMsg.blocks[0]!,
        toolCall: { ...askMsg.blocks[0]!.toolCall!, result: 'main' },
      }],
    }
    rerender(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[answeredMsg]}
        pendingQuestions={[]}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    expect(screen.queryByTestId('ask-human-form')).toBeNull()

    // Phase 3: The user sends a new message. The transcript re-seeds, and
    // the new messages array does NOT include the tool_result (simulating
    // a limited HTTP seed window or a streaming gap). The old ASK_HUMAN
    // form must NOT be revived.
    rerender(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[askMsg]} // same tool call, but result is gone again
        pendingQuestions={[]}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    expect(screen.queryByTestId('ask-human-form')).toBeNull()
  })

  it('typing + Enter submits the Other textarea', () => {
    const messages = [makeAskMessage([{ label: 'main', description: 'd' }])]
    const pendingQuestions = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    const onAnswerText = vi.fn(() => Promise.resolve(true))
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    const ta = screen.getByPlaceholderText('Type your own answer…') as HTMLTextAreaElement
    fireEvent.change(ta, { target: { value: 'my custom answer' } })
    fireEvent.keyDown(ta, { key: 'Enter' })
    expect(onAnswerText).toHaveBeenCalledWith('q1', 'my custom answer')
  })

  it('Shift+Enter inserts a newline (does NOT submit)', () => {
    const messages = [makeAskMessage([{ label: 'main', description: 'd' }])]
    const pendingQuestions = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    const onAnswerText = vi.fn(() => Promise.resolve(true))
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    const ta = screen.getByPlaceholderText('Type your own answer…') as HTMLTextAreaElement
    fireEvent.change(ta, { target: { value: 'line1' } })
    fireEvent.keyDown(ta, { key: 'Enter', shiftKey: true })
    expect(onAnswerText).not.toHaveBeenCalled()
  })

  it('Escape cancels (calls onCancelQuestion)', () => {
    const messages = [makeAskMessage([{ label: 'main', description: 'd' }])]
    const pendingQuestions = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    const onCancel = vi.fn()
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={() => Promise.resolve(true)}
        onCancelQuestion={onCancel}
      />,
    )
    const ta = screen.getByPlaceholderText('Type your own answer…') as HTMLTextAreaElement
    fireEvent.keyDown(ta, { key: 'Escape' })
    expect(onCancel).toHaveBeenCalledWith('q1')
  })

  it('does NOT render the form for the confirmation gate (no options)', () => {
    // A confirmation-gate question: "Allow SHELL_EXEC {...}? [y/N] " — no options.
    const messages: Message[] = [{
      id: 'm1',
      entryId: 'e1',
      agentName: 'Seal',
      agentStatus: 'completed',
      timestamp: '2024-06-01 12:00:00',
      blocks: [{
        id: 'b1',
        toolCall: {
          id: 'tool-1',
          name: 'SHELL_EXEC',
          input: { command: 'ls' },
        },
      }],
      rawJson: '{}',
    }]
    const pendingQuestions = [{
      id: 'q1',
      question: 'Allow SHELL_EXEC {"command":"ls"}? [y/N] ',
      createdAt: new Date().toISOString(),
    }]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestion={() => {}}
        onCancelQuestion={() => {}}
        onAnswerQuestionText={() => Promise.resolve(true)}
      />,
    )
    // The inline-approval panel renders (not the AskHumanForm).
    expect(screen.getByTestId('inline-approval')).toBeTruthy()
    expect(screen.queryByTestId('ask-human-form')).toBeNull()
  })

  it('XSS: a label with HTML is rendered as literal text (no <img>)', () => {
    const xssLabel = '<img src=x onerror=alert(1)>'
    const messages = [makeAskMessage([{ label: xssLabel }])]
    const pendingQuestions = [makePendingQuestion([{ label: xssLabel }])]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={() => Promise.resolve(true)}
        onCancelQuestion={() => {}}
      />,
    )
    // The label is rendered as text, not as HTML — no <img> element.
    expect(screen.queryByRole('img')).toBeNull()
    expect(screen.getByText(xssLabel)).toBeTruthy()
  })

  // ── Open-ended ASK_HUMAN (no options) ──────────────────────────────────
  // Regression (session 20260812-001914-833): when the model calls ASK_HUMAN
  // WITHOUT an `options` array (an open-ended question), the frontend failed
  // to correlate the pending question with the tool call. `matchesToolCall`
  // only matched ASK_HUMAN when `pq.options.length > 0`, so the open-ended
  // case fell through to the "Allow <NAME> <JSON>?" confirmation-gate regex
  // (which didn't match), and no form rendered. The AskHumanForm must render
  // for open-ended questions too — with the textarea as the only input
  // (no option buttons).

  function makeOpenAskMessage(question: string, overrides: Partial<Message> = {}): Message {
    return {
      id: 'm1',
      entryId: 'e1',
      agentName: 'Seal',
      agentStatus: 'completed',
      timestamp: '2024-06-01 12:00:00',
      blocks: [{
        id: 'b1',
        toolCall: {
          id: 'tool-1',
          name: 'ASK_HUMAN',
          input: { question },
        },
      }],
      rawJson: '{}',
      ...overrides,
    }
  }

  function makeOpenPendingQuestion(question: string, overrides: Partial<{ id: string; question: string; createdAt: string; options: undefined; meta: undefined }> = {}): {
    id: string; question: string; createdAt: string; options: undefined; meta: undefined
  } {
    return {
      id: 'q1',
      question,
      createdAt: new Date().toISOString(),
      options: undefined,
      meta: undefined,
      ...overrides,
    }
  }

  it('renders the AskHumanForm for an open-ended ASK_HUMAN (no options)', () => {
    const messages = [makeOpenAskMessage('I am Zoe. Who are you?')]
    const pendingQuestions = [makeOpenPendingQuestion('I am Zoe. Who are you?')]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={() => Promise.resolve(true)}
        onCancelQuestion={() => {}}
      />,
    )
    // The AskHumanForm renders (the free-text textarea is the question UI).
    expect(screen.getByTestId('ask-human-form')).toBeTruthy()
    expect(screen.getByText('I am Zoe. Who are you?')).toBeTruthy()
    expect(screen.getByPlaceholderText('Type your own answer…')).toBeTruthy()
  })

  it('does NOT render the inline-approval panel for open-ended ASK_HUMAN', () => {
    const messages = [makeOpenAskMessage('I am Zoe. Who are you?')]
    const pendingQuestions = [makeOpenPendingQuestion('I am Zoe. Who are you?')]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestion={() => {}}
        onCancelQuestion={() => {}}
        onAnswerQuestionText={() => Promise.resolve(true)}
      />,
    )
    // The inline-approval panel (Yes/Reject) is for the confirmation gate,
    // NOT for open-ended ASK_HUMAN.
    expect(screen.queryByTestId('inline-approval')).toBeNull()
    expect(screen.getByTestId('ask-human-form')).toBeTruthy()
  })

  it('typing + Enter submits the open-ended ASK_HUMAN answer', () => {
    const messages = [makeOpenAskMessage('What is your name?')]
    const pendingQuestions = [makeOpenPendingQuestion('What is your name?')]
    const onAnswerText = vi.fn(() => Promise.resolve(true))
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={onAnswerText}
        onCancelQuestion={() => {}}
      />,
    )
    const ta = screen.getByPlaceholderText('Type your own answer…') as HTMLTextAreaElement
    fireEvent.change(ta, { target: { value: 'Mighty' } })
    fireEvent.keyDown(ta, { key: 'Enter' })
    expect(onAnswerText).toHaveBeenCalledWith('q1', 'Mighty')
  })

  it('Escape cancels an open-ended ASK_HUMAN', () => {
    const messages = [makeOpenAskMessage('What is your name?')]
    const pendingQuestions = [makeOpenPendingQuestion('What is your name?')]
    const onCancel = vi.fn()
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={() => Promise.resolve(true)}
        onCancelQuestion={onCancel}
      />,
    )
    const ta = screen.getByPlaceholderText('Type your own answer…') as HTMLTextAreaElement
    fireEvent.keyDown(ta, { key: 'Escape' })
    expect(onCancel).toHaveBeenCalledWith('q1')
  })

  // ── Pinned-to-bottom behavior ──────────────────────────────────────
  // The AskHumanForm should render at the bottom of the transcript (pinned
  // between the scroll area and the input area), NOT inline inside the
  // tool-call block. This ensures the question is always visible even when
  // background sub-agents add entries that would push an inline form up.
  // The inline tool-call block shows a collapsed "needs input" indicator
  // without the question text (avoiding duplication).

  it('AskHumanForm is NOT rendered inside the tool-call block (not inline)', () => {
    const messages = [makeAskMessage([{ label: 'main', description: 'd' }])]
    const pendingQuestions = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    const { container } = render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={() => Promise.resolve(true)}
        onCancelQuestion={() => {}}
      />,
    )
    // The tool-call block should NOT contain the ask-human-form
    const toolCallBlock = container.querySelector('.tool-call')
    expect(toolCallBlock).toBeTruthy()
    expect(toolCallBlock!.querySelector('[data-testid="ask-human-form"]')).toBeNull()
  })

  it('AskHumanForm is rendered outside the scroll area (pinned at bottom)', () => {
    const messages = [makeAskMessage([{ label: 'main', description: 'd' }])]
    const pendingQuestions = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    const { container } = render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={() => Promise.resolve(true)}
        onCancelQuestion={() => {}}
      />,
    )
    // The ask-human-form should be a sibling of the scroll area, not inside it
    const scrollArea = container.querySelector('.overflow-y-auto')
    const form = screen.getByTestId('ask-human-form')
    expect(scrollArea).toBeTruthy()
    expect(scrollArea!.contains(form)).toBe(false)
  })

  it('question text is NOT shown in the tool-call header when pending (no duplication)', () => {
    const messages = [makeAskMessage([{ label: 'main', description: 'd' }])]
    const pendingQuestions = [makePendingQuestion([{ label: 'main', description: 'd' }])]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        pendingQuestions={pendingQuestions}
        onAnswerQuestionText={() => Promise.resolve(true)}
        onCancelQuestion={() => {}}
      />,
    )
    // The question text should appear exactly once — in the pinned form at
    // the bottom, not in the tool-call header summary.
    const allQuestionTexts = screen.getAllByText('which branch?')
    expect(allQuestionTexts.length).toBe(1)
  })

  it('question text IS shown in the tool-call header when answered (transcript record)', () => {
    const messages: Message[] = [{
      id: 'm1',
      entryId: 'e1',
      agentName: 'Seal',
      agentStatus: 'completed',
      timestamp: '2024-06-01 12:00:00',
      blocks: [{
        id: 'b1',
        toolCall: {
          id: 'tool-1',
          name: 'ASK_HUMAN',
          input: { question: 'which branch?', options: [{ label: 'main', description: 'd' }] },
          result: 'main',
        },
      }],
      rawJson: '{}',
    }]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
      />,
    )
    // The answered ASK_HUMAN shows the question text in the header as a
    // transcript record.
    expect(screen.getByText('which branch?')).toBeTruthy()
    expect(screen.queryByTestId('ask-human-form')).toBeNull()
  })

  // ── Stop button tests ───────────────────────────────────────────────
  describe('StopButton', () => {
    function makeThinkingMessage(): Message {
      return {
        id: 'm1',
        entryId: 'e1',
        agentName: 'claude-sonnet-4-20250514',
        agentStatus: 'thinking',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ id: 'b1', text: 'Thinking…' }],
      }
    }

    it('renders the stop button when sending is true and onStop is provided', () => {
      const onStop = vi.fn()
      const session = makeSession({ id: 's1' })
      const messages = [makeThinkingMessage()]
      render(
        <ChatArea
          selectedAgent={makeAgent({ status: 'thinking' })}
          selectedSession={session}
          messages={messages}
          sending={true}
          onStop={onStop}
        />,
      )
      const btn = screen.getByLabelText('Stop the current turn')
      expect(btn).toBeTruthy()
    })

    it('does not render the stop button when sending is false', () => {
      const onStop = vi.fn()
      const session = makeSession({ id: 's1' })
      const messages = [makeThinkingMessage()]
      render(
        <ChatArea
          selectedAgent={makeAgent({ status: 'thinking' })}
          selectedSession={session}
          messages={messages}
          sending={false}
          onStop={onStop}
        />,
      )
      expect(screen.queryByLabelText('Stop the current turn')).toBeNull()
    })

    it('does not render the stop button when onStop is not provided', () => {
      const session = makeSession({ id: 's1' })
      const messages = [makeThinkingMessage()]
      render(
        <ChatArea
          selectedAgent={makeAgent({ status: 'thinking' })}
          selectedSession={session}
          messages={messages}
          sending={true}
        />,
      )
      expect(screen.queryByLabelText('Stop the current turn')).toBeNull()
    })

    it('calls onStop when the stop button is clicked', () => {
      const onStop = vi.fn()
      const session = makeSession({ id: 's1' })
      const messages = [makeThinkingMessage()]
      render(
        <ChatArea
          selectedAgent={makeAgent({ status: 'thinking' })}
          selectedSession={session}
          messages={messages}
          sending={true}
          onStop={onStop}
        />,
      )
      const btn = screen.getByLabelText('Stop the current turn')
      fireEvent.click(btn)
      expect(onStop).toHaveBeenCalledTimes(1)
    })

    it('stop button disappears when sending transitions from true to false', () => {
      const onStop = vi.fn()
      const session = makeSession({ id: 's1' })
      const messages = [makeThinkingMessage()]
      const { rerender } = render(
        <ChatArea
          selectedAgent={makeAgent({ status: 'thinking' })}
          selectedSession={session}
          messages={messages}
          sending={true}
          onStop={onStop}
        />,
      )
      expect(screen.getByLabelText('Stop the current turn')).toBeTruthy()
      rerender(
        <ChatArea
          selectedAgent={makeAgent({ status: 'idle' })}
          selectedSession={session}
          messages={messages}
          sending={false}
          onStop={onStop}
        />,
      )
      expect(screen.queryByLabelText('Stop the current turn')).toBeNull()
    })

    // ── Activity-stream-driven visibility ───────────────────────────────
    // The `sending` flag is only true during the POST /send round-trip.
    // Once the POST completes, the agent is still thinking but `sending`
    // is false. The stop button must stay visible as long as the session
    // is actively thinking, driven by the `isSessionThinking` prop (which
    // the parent derives from the live activity stream).
    it('renders the stop button when isSessionThinking is true and sending is false', () => {
      const onStop = vi.fn()
      const session = makeSession({ id: 's1' })
      const messages = [makeThinkingMessage()]
      render(
        <ChatArea
          selectedAgent={makeAgent({ status: 'thinking' })}
          selectedSession={session}
          messages={messages}
          sending={false}
          isSessionThinking={true}
          onStop={onStop}
        />,
      )
      expect(screen.getByLabelText('Stop the current turn')).toBeTruthy()
    })

    it('stop button stays visible when sending transitions to false but isSessionThinking stays true', () => {
      const onStop = vi.fn()
      const session = makeSession({ id: 's1' })
      const messages = [makeThinkingMessage()]
      const { rerender } = render(
        <ChatArea
          selectedAgent={makeAgent({ status: 'thinking' })}
          selectedSession={session}
          messages={messages}
          sending={true}
          isSessionThinking={true}
          onStop={onStop}
        />,
      )
      expect(screen.getByLabelText('Stop the current turn')).toBeTruthy()
      // POST /send completes → sending flips to false, but the session is
      // still thinking (activity stream reports 'thinking'). The stop
      // button must remain visible.
      rerender(
        <ChatArea
          selectedAgent={makeAgent({ status: 'thinking' })}
          selectedSession={session}
          messages={messages}
          sending={false}
          isSessionThinking={true}
          onStop={onStop}
        />,
      )
      expect(screen.getByLabelText('Stop the current turn')).toBeTruthy()
    })

    it('does not render the stop button when both sending and isSessionThinking are false', () => {
      const onStop = vi.fn()
      const session = makeSession({ id: 's1' })
      const messages = [makeThinkingMessage()]
      render(
        <ChatArea
          selectedAgent={makeAgent({ status: 'idle' })}
          selectedSession={session}
          messages={messages}
          sending={false}
          isSessionThinking={false}
          onStop={onStop}
        />,
      )
      expect(screen.queryByLabelText('Stop the current turn')).toBeNull()
    })
  })
})

// ── Synthesized pending ASK_HUMAN (server restart recovery) ─────────────
// When the server restarts, the in-memory AskReplyStore is wiped, so
// fetchPendingQuestions returns []. But the transcript still has the
// ASK_HUMAN tool_use block with no matching tool_result. The frontend
// should synthesize a PendingQuestion from the tool call input so the
// user can still see and interact with the question UI.
describe('Synthesized pending ASK_HUMAN', () => {
  function makeAskMessageWithResult(opts: { label: string; description?: string }[]): Message {
    return {
      id: 'm1',
      entryId: 'e1',
      agentName: 'Seal',
      agentStatus: 'completed',
      timestamp: '2024-06-01 12:00:00',
      blocks: [{
        id: 'b1',
        toolCall: {
          id: 'tool-1',
          name: 'ASK_HUMAN',
          input: { question: 'which branch?', options: opts },
          result: 'main',
        },
      }],
      rawJson: '{}',
    }
  }

  function makeSynthAskMessage(opts: { label: string; description?: string }[], overrides: Partial<Message> = {}): Message {
    return {
      id: 'm1',
      entryId: 'e1',
      agentName: 'Seal',
      agentStatus: 'completed',
      timestamp: '2024-06-01 12:00:00',
      blocks: [{
        id: 'b1',
        toolCall: {
          id: 'tool-1',
          name: 'ASK_HUMAN',
          input: { question: 'which branch?', options: opts },
        },
      }],
      rawJson: '{}',
      ...overrides,
    }
  }

  function makeSynthOpenAskMessage(question: string): Message {
    return {
      id: 'm1',
      entryId: 'e1',
      agentName: 'Seal',
      agentStatus: 'completed',
      timestamp: '2024-06-01 12:00:00',
      blocks: [{
        id: 'b1',
        toolCall: {
          id: 'tool-1',
          name: 'ASK_HUMAN',
          input: { question },
        },
      }],
      rawJson: '{}',
    }
  }

  it('renders AskHumanForm from synthesized question when no real pending question exists', () => {
    const messages = [makeSynthAskMessage([
      { label: 'main', description: 'the default branch' },
      { label: 'develop', description: 'the integration branch' },
    ])]
    // No pendingQuestions prop — simulates server restart (empty store)
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        onSend={() => {}}
      />,
    )
    // The AskHumanForm should render with the question and options
    // derived from the tool call input
    expect(screen.getByTestId('ask-human-form')).toBeTruthy()
    expect(screen.getByText('which branch?')).toBeTruthy()
    expect(screen.getByText('main')).toBeTruthy()
    expect(screen.getByText('develop')).toBeTruthy()
    expect(screen.getByPlaceholderText('Type your own answer…')).toBeTruthy()
  })

  it('does NOT synthesize a pending question when the ASK_HUMAN has a result', () => {
    const messages = [makeAskMessageWithResult([
      { label: 'main', description: 'd' },
    ])]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        onSend={() => {}}
      />,
    )
    // No AskHumanForm — the question was already answered (has a result)
    expect(screen.queryByTestId('ask-human-form')).toBeNull()
  })

  it('synthesized question submit sends answer as a regular user message', () => {
    const messages = [makeSynthAskMessage([
      { label: 'main', description: 'd' },
    ])]
    const onSend = vi.fn()
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        onSend={onSend}
      />,
    )
    // Click a stock button — should call onSend with the label
    fireEvent.click(screen.getByText('main'))
    expect(onSend).toHaveBeenCalledWith('main')
  })

  it('synthesized open-ended ASK_HUMAN (no options) renders the form', () => {
    const messages = [makeSynthOpenAskMessage('What is your name?')]
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={messages}
        onSend={() => {}}
      />,
    )
    expect(screen.getByTestId('ask-human-form')).toBeTruthy()
    expect(screen.getByText('What is your name?')).toBeTruthy()
    expect(screen.getByPlaceholderText('Type your own answer…')).toBeTruthy()
  })

  // Regression (session 20261201-130310-284): the operator answered an
  // ASK_HUMAN by typing in the composer. The answer unblocked the turn, which
  // then ran for another 25 messages — but no tool_result for the ask ever
  // landed in the transcript. Synthesis read "no tool_result" as "still
  // pending" and re-rendered the question form on EVERY visit to the session,
  // long after it had been answered.
  //
  // A blocking ASK_HUMAN is by construction the last thing the agent
  // produced: the loop is parked on the answer slot, so it emits nothing
  // while waiting. Any message following the ask is therefore proof that the
  // ask was resolved, whether or not its tool_result survived into the window.
  it('does NOT synthesize when the unanswered ASK_HUMAN is mid-transcript', () => {
    const askMsg = makeSynthAskMessage([{ label: 'Orchestrated', description: 'd' }])
    const laterMsg: Message = {
      id: 'm2',
      entryId: 'e2',
      agentName: 'Seal',
      agentStatus: 'completed',
      timestamp: '2024-06-01 12:01:00',
      blocks: [{ id: 'b2', text: 'I will execute the 11 work units myself.' }],
      rawJson: '{}',
    }
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[askMsg, laterMsg]}
        onSend={() => {}}
      />,
    )
    // The operator already answered this; the form must not reappear.
    expect(screen.queryByTestId('ask-human-form')).toBeNull()
  })

  // The converse, pinned so the fix above cannot be satisfied by disabling
  // synthesis outright: a genuine server-restart recovery has the ask as the
  // final message, and must still render.
  it('still synthesizes when the unanswered ASK_HUMAN is the LAST message', () => {
    const earlier: Message = {
      id: 'm0',
      entryId: 'e0',
      agentName: 'You',
      agentStatus: 'completed',
      timestamp: '2024-06-01 11:59:00',
      blocks: [{ id: 'b0', text: 'start' }],
      rawJson: '{}',
    }
    const askMsg = makeSynthAskMessage([{ label: 'main', description: 'd' }])
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        messages={[earlier, askMsg]}
        onSend={() => {}}
      />,
    )
    expect(screen.getByTestId('ask-human-form')).toBeTruthy()
  })
})

// ── Scroll-to-bottom behavior ──────────────────────────────────────────────

describe('Scroll-to-bottom behavior', () => {
  function makeMessages(prefix: string, count: number): Message[] {
    return Array.from({ length: count }, (_, i) => ({
      id: `${prefix}-m${i}`,
      entryId: `${prefix}-e${i}`,
      agentName: i % 2 === 0 ? 'You' : 'Assistant',
      agentStatus: 'completed' as const,
      timestamp: '2024-06-01 12:00:00',
      blocks: [{ id: `${prefix}-b${i}`, text: `Message ${i}` }],
      rawJson: '{}',
    }))
  }

  beforeEach(() => {
    // jsdom doesn't implement layout, so scrollTo/scrollIntoView are no-ops.
    // We spy on them to verify the scroll behavior is triggered.
    // Restore stubs after each test.
    cleanup()
  })

  it('"Scroll to bottom" button sets pin-to-bottom so subsequent streaming auto-scrolls', () => {
    // The scroll-to-bottom button must set wasAtBottom=true (pin-to-bottom
    // mode) so that new streaming messages auto-scroll. We verify this by
    // checking that after clicking the button, a new message arrival
    // triggers scrollIntoView on the messages-end sentinel.
    const msgsA = makeMessages('a', 3)
    const scrollIntoViewSpy = vi.fn()
    const scrollToSpy = vi.fn()

    // Override the no-op stubs with spies.
    const origScrollIntoView = Element.prototype.scrollIntoView
    const origScrollTo = Element.prototype.scrollTo
    Element.prototype.scrollIntoView = scrollIntoViewSpy as unknown as typeof Element.prototype.scrollIntoView
    Element.prototype.scrollTo = scrollToSpy as unknown as typeof Element.prototype.scrollTo

    try {
      const { rerender } = render(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgsA}
        />,
      )
      // Clear calls from initial render effects.
      scrollIntoViewSpy.mockClear()
      scrollToSpy.mockClear()

      // Click the "Scroll to bottom" button.
      fireEvent.click(screen.getByLabelText('Scroll to bottom'))
      // The button calls scrollTo directly.
      expect(scrollToSpy).toHaveBeenCalled()

      // Now simulate a new streaming message arriving. Because the button
      // pinned to bottom, the sticky-bottom effect should fire scrollTo.
      scrollToSpy.mockClear()
      const msgsWithNew = [...msgsA, {
        id: 'a-m3',
        entryId: 'a-e3',
        agentName: 'Assistant',
        agentStatus: 'completed' as const,
        timestamp: '2024-06-01 12:00:01',
        blocks: [{ id: 'a-b3', text: 'New streaming message' }],
        rawJson: '{}',
      }]
      rerender(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgsWithNew}
        />,
      )
      // sticky-bottom scroll should have been called.
      expect(scrollToSpy).toHaveBeenCalled()
    } finally {
      Element.prototype.scrollIntoView = origScrollIntoView
      Element.prototype.scrollTo = origScrollTo
    }
  })

  it('switching sessions scrolls to bottom of the new session', () => {
    // When the user switches from session s1 to session s2, the transcript
    // must scroll to the bottom of s2's messages. The session-switch scroll
    // uses scrollTo on the scroller directly (in a useLayoutEffect for
    // pre-paint positioning). The scroll is deferred to the render AFTER
    // the session change — on the session-change render itself, the
    // messages prop is stale (still from the previous session), because
    // useTranscriptStream's effect runs after ChatArea's useLayoutEffect.
    // We simulate this two-phase behavior with two rerenders. We spy on scrollTo and
    // scrollIntoView — the session-switch fires scrollTo, and the
    // sticky-bottom effect also fires scrollIntoView (wasAtBottom is true
    // after the switch).
    const msgsA = makeMessages('a', 3)
    const msgsB = makeMessages('b', 5)

    const scrollIntoViewSpy = vi.fn()
    const scrollToSpy = vi.fn()
    const origScrollIntoView = Element.prototype.scrollIntoView
    const origScrollTo = Element.prototype.scrollTo
    Element.prototype.scrollIntoView = scrollIntoViewSpy as unknown as typeof Element.prototype.scrollIntoView
    Element.prototype.scrollTo = scrollToSpy as unknown as typeof Element.prototype.scrollTo

    try {
      const { rerender } = render(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgsA}
        />,
      )
      // Clear calls from initial render.
      scrollIntoViewSpy.mockClear()
      scrollToSpy.mockClear()

      // Phase 1: session changes to s2, but messages are still from s1.
      // (In the real app, useTranscriptStream's effect hasn't run yet.)
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's2' })}
            messages={msgsA}
          />,
        )
      })
      // scrollTo must NOT have fired — messages are stale.
      expect(scrollToSpy).not.toHaveBeenCalled()

      // Phase 2: messages arrive for s2 (useTranscriptStream's effect
      // completes, triggering a re-render with s2's messages).
      // Clear calls from phase 1.
      scrollToSpy.mockClear()
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's2' })}
            messages={msgsB}
          />,
        )
      })

      // The deferred scroll-to-bottom should now have fired via scrollTo.
      expect(scrollToSpy).toHaveBeenCalled()
    } finally {
      Element.prototype.scrollIntoView = origScrollIntoView
      Element.prototype.scrollTo = origScrollTo
    }
  })

  it('after session switch, subsequent streaming messages auto-scroll (sticky-bottom not broken)', () => {
    // Regression test: after switching sessions, the sticky-bottom state
    // must not be permanently broken. New messages arriving in the new
    // session should auto-scroll. The sticky-bottom effect uses
    // scrollIntoView on the sentinel div (wasAtBottom is true after the
    // switch), so we spy on scrollIntoView.
    const msgsA = makeMessages('a', 3)
    const msgsB = makeMessages('b', 5)

    const scrollIntoViewSpy = vi.fn()
    const scrollToSpy = vi.fn()
    const origScrollIntoView = Element.prototype.scrollIntoView
    const origScrollTo = Element.prototype.scrollTo
    Element.prototype.scrollIntoView = scrollIntoViewSpy as unknown as typeof Element.prototype.scrollIntoView
    Element.prototype.scrollTo = scrollToSpy as unknown as typeof Element.prototype.scrollTo

    try {
      const { rerender } = render(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgsA}
        />,
      )

      // Switch to session s2.
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's2' })}
            messages={msgsB}
          />,
        )
      })

      // Clear calls from session switch.
      scrollToSpy.mockClear()

      // A new message arrives in s2 (streaming update — same first id, count+1).
      const msgsWithNew = [...msgsB, {
        id: 'b-m5',
        entryId: 'b-e5',
        agentName: 'Assistant',
        agentStatus: 'completed' as const,
        timestamp: '2024-06-01 12:00:01',
        blocks: [{ id: 'b-b5', text: 'New message in s2' }],
        rawJson: '{}',
      }]
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's2' })}
            messages={msgsWithNew}
          />,
        )
      })

      // Sticky-bottom scroll should have fired for the new message.
      expect(scrollToSpy).toHaveBeenCalled()
    } finally {
      Element.prototype.scrollIntoView = origScrollIntoView
     Element.prototype.scrollTo = origScrollTo
    }
  })

  it('switching to a loading session scrolls to bottom once messages arrive', () => {
    // Regression test for the cache-miss case: when switching to a session
    // whose messages haven't loaded yet (loading=true), the scroll must be
    // deferred until the real messages arrive. The scroll intent persists
    // across the loading → messages-ready transition.
    const msgsA = makeMessages('a', 3)
    const msgsB = makeMessages('b', 5)

    const scrollToSpy = vi.fn()
    const origScrollTo = Element.prototype.scrollTo
    Element.prototype.scrollTo = scrollToSpy as unknown as typeof Element.prototype.scrollTo

    try {
      const { rerender } = render(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgsA}
        />,
      )
      // Clear calls from initial render.
      scrollToSpy.mockClear()

      // Switch to session s2 — messages not loaded yet (loading=true).
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's2' })}
            messages={[]}
            loading={true}
          />,
        )
      })
      // scrollTo must NOT have fired during loading (nothing to scroll to).
      expect(scrollToSpy).not.toHaveBeenCalled()

      // Messages arrive (loading completes).
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's2' })}
            messages={msgsB}
            loading={false}
          />,
        )
      })
      // Now scrollTo should have fired — we scrolled to the bottom.
      expect(scrollToSpy).toHaveBeenCalled()
    } finally {
      Element.prototype.scrollTo = origScrollTo
    }
  })
})

describe('Scroll-to-top behavior', () => {
  function makeMessages(prefix: string, count: number): Message[] {
    return Array.from({ length: count }, (_, i) => ({
      id: `${prefix}-m${i}`,
      entryId: `${prefix}-e${i}`,
      agentName: i % 2 === 0 ? 'You' : 'Assistant',
      agentStatus: 'completed' as const,
      timestamp: '2024-06-01 12:00:00',
      blocks: [{ id: `${prefix}-b${i}`, text: `Message ${i}` }],
      rawJson: '{}',
    }))
  }

  beforeEach(() => {
    cleanup()
  })

  it('"Scroll to top" with hasMore calls loadFromBeginning and scrolls to top when entries arrive', () => {
    // When hasMore is true and the user clicks "Scroll to top", the
    // component calls loadFromBeginning() to fetch the oldest entries.
    // When those entries arrive (messages prop changes), the scroller
    // must scroll to top: 0 — NOT to the bottom (which is the
    // sticky-bottom default). This is the regression: the sticky-bottom
    // effect was firing after loadFromBeginning because wasAtBottom was
    // still true from the initial session load.
    const msgsLatest = makeMessages('latest', 3)
    const msgsOldest = makeMessages('oldest', 3)

    const loadFromBeginning = vi.fn()
    const scrollToSpy = vi.fn()
    const scrollIntoViewSpy = vi.fn()

    const origScrollTo = Element.prototype.scrollTo
    const origScrollIntoView = Element.prototype.scrollIntoView
    Element.prototype.scrollTo = scrollToSpy as unknown as typeof Element.prototype.scrollTo
    Element.prototype.scrollIntoView = scrollIntoViewSpy as unknown as typeof Element.prototype.scrollIntoView

    try {
      const { rerender } = render(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgsLatest}
          hasMore={true}
          loadFromBeginning={loadFromBeginning}
        />,
      )
      // Clear calls from initial render effects.
      scrollToSpy.mockClear()
      scrollIntoViewSpy.mockClear()

      // Click "Scroll to top" — should call loadFromBeginning.
      fireEvent.click(screen.getByLabelText('Scroll to top'))
      expect(loadFromBeginning).toHaveBeenCalledTimes(1)

      // Clear any calls from the click's re-render effects.
      scrollToSpy.mockClear()
      scrollIntoViewSpy.mockClear()

      // Simulate the WS chunk arriving: entries replaced with oldest.
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's1' })}
            messages={msgsOldest}
            hasMore={false}
            loadFromBeginning={loadFromBeginning}
          />,
        )
      })

      // The scroller must have been scrolled to top: 0, not to the
      // bottom. scrollTo({ top: 0 }) should have been called.
      const topZeroCalls = scrollToSpy.mock.calls.filter(
        (args) => args[0] !== undefined && (args[0] as { top?: number }).top === 0,
      )
      expect(topZeroCalls.length).toBeGreaterThan(0)

      // scrollIntoView (sticky-bottom) must NOT have fired after the
      // entries arrived — that would scroll to the bottom of the new
      // entries instead of the top.
      expect(scrollIntoViewSpy).not.toHaveBeenCalled()
    } finally {
      Element.prototype.scrollTo = origScrollTo
      Element.prototype.scrollIntoView = origScrollIntoView
    }
  })

  it('scrolling to bottom when isViewingLatest is false triggers loadLatest', () => {
    // When the user has jumped to the beginning (loadFromBeginning) and
    // then scrolls back to the bottom via mouse/keyboard, the transcript
    // should call loadLatest to fetch the latest entries. We verify by
    // passing isViewingLatest={false} and checking that loadLatest is
    // called on mount (jsdom's scroll dimensions are all 0, so the
    // listener detects "at bottom" immediately).
    const msgsA = makeMessages('a', 3)
    const loadLatest = vi.fn()
    const scrollToSpy = vi.fn()
    const origScrollTo = Element.prototype.scrollTo
    Element.prototype.scrollTo = scrollToSpy as unknown as typeof Element.prototype.scrollTo

    try {
      render(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgsA}
          isViewingLatest={false}
          loadLatest={loadLatest}
        />,
      )
      // The scroll listener runs onScroll() on mount. In jsdom, all
      // scroll dimensions are 0, so wasAtBottom is true. With
      // isViewingLatest=false, loadLatest should be called.
      expect(loadLatest).toHaveBeenCalledTimes(1)
    } finally {
      Element.prototype.scrollTo = origScrollTo
    }
  })

  it('scrolling to bottom when isViewingLatest is true does NOT trigger loadLatest', () => {
    // When the user is already viewing the latest entries, scrolling to
    // the bottom should NOT call loadLatest (no unnecessary fetch).
    const msgsA = makeMessages('a', 3)
    const loadLatest = vi.fn()
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={makeSession({ id: 's1' })}
        messages={msgsA}
        isViewingLatest={true}
        loadLatest={loadLatest}
      />,
    )
    expect(loadLatest).not.toHaveBeenCalled()
  })
})

// ── WebSocket connection state banner ─────────────────────────────────────
//
// The transcript's only data path is the WebSocket. When the socket dies,
// the transcript silently stops updating — the user has no idea whether
// the agent is thinking or the connection is broken. These tests pin the
// banner that makes the state visible.

describe('ChatArea connection state banner', () => {
  const renderWith = (props: Record<string, unknown> = {}) =>
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={makeSession({ id: 's1' })}
        messages={[]}
        {...props}
      />,
    )

  it('shows no banner while the stream is live', () => {
    renderWith({ streamStatus: 'live' satisfies StreamStatus })
    expect(screen.queryByTestId('ws-connection-banner')).toBeNull()
  })

  it('shows a reconnecting banner when the stream is reconnecting', () => {
    renderWith({ streamStatus: 'reconnecting' satisfies StreamStatus })
    const banner = screen.getByTestId('ws-connection-banner')
    expect(banner.textContent).toMatch(/reconnect/i)
  })

  it('shows a banner when the stream is still connecting', () => {
    renderWith({ streamStatus: 'connecting' satisfies StreamStatus })
    expect(screen.getByTestId('ws-connection-banner')).toBeTruthy()
  })

  it('shows the last error text in the banner when present', () => {
    renderWith({
      streamStatus: 'reconnecting' satisfies StreamStatus,
      streamError: 'connection closed (code 1006)',
    })
    expect(screen.getByTestId('ws-connection-banner').textContent).toContain('connection closed (code 1006)')
  })

  it('does not show a banner when the stream is closed by the user', () => {
    // 'closed' is the terminal state after an explicit client.close();
    // warning about it would be noise.
    renderWith({ streamStatus: 'closed' satisfies StreamStatus })
    expect(screen.queryByTestId('ws-connection-banner')).toBeNull()
  })

  it('does not show a banner for the replaying state (a normal, transient state)', () => {
    renderWith({ streamStatus: 'replaying' satisfies StreamStatus })
    expect(screen.queryByTestId('ws-connection-banner')).toBeNull()
  })

  it('keeps the transcript readable while the banner is shown', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        agentName: 'You',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ text: 'a message that must stay visible' }],
      },
    ]
    renderWith({ messages, streamStatus: 'reconnecting' })
    expect(screen.getByTestId('ws-connection-banner')).toBeTruthy()
    expect(screen.getByText('a message that must stay visible')).toBeTruthy()
  })
})

// ── WebSocket connection modal (terminal disconnect) ──────────────────────
//
// A brief disconnect is self-healing and deserves only a banner. A
// PERSISTENT one (the gateway is down, or the port is wrong) leaves the
// transcript frozen with no way for the user to know why. Once the
// reconnect ladder has been exhausted, the UI escalates to a modal.

describe('ChatArea connection modal', () => {
  const renderWith = (props: Record<string, unknown> = {}) =>
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={makeSession({ id: 's1' })}
        messages={[]}
        streamStatus={'reconnecting'}
        streamReconnectAttempts={WS_RECONNECT_ALERT_THRESHOLD}
        {...props}
      />,
    )

  it('shows no modal before the attempt threshold is reached', () => {
    renderWith({ streamReconnectAttempts: WS_RECONNECT_ALERT_THRESHOLD - 1 })
    expect(screen.queryByTestId('ws-connection-modal')).toBeNull()
  })

  it('shows the modal once the attempt threshold is reached', () => {
    renderWith({ streamReconnectAttempts: WS_RECONNECT_ALERT_THRESHOLD })
    expect(screen.getByTestId('ws-connection-modal')).toBeTruthy()
  })

  it('states that live updates are unavailable and the transcript may be stale', () => {
    renderWith({})
    const modal = screen.getByTestId('ws-connection-modal')
    expect(modal.textContent).toMatch(/unavailable/i)
    expect(modal.textContent).toMatch(/out of date|stale/i)
  })

  it('shows the last error when present', () => {
    renderWith({ streamError: 'connection closed (code 1006)' })
    expect(screen.getByTestId('ws-connection-modal').textContent).toContain('connection closed (code 1006)')
  })

  it('the "Reconnect now" action calls the reconnect callback', () => {
    const onStreamReconnect = vi.fn()
    renderWith({ onStreamReconnect })
    fireEvent.click(screen.getByTestId('ws-connection-reconnect'))
    expect(onStreamReconnect).toHaveBeenCalledTimes(1)
  })

  it('"Dismiss" closes the modal but the banner remains', () => {
    renderWith({})
    expect(screen.getByTestId('ws-connection-modal')).toBeTruthy()
    fireEvent.click(screen.getByTestId('ws-connection-dismiss'))
    expect(screen.queryByTestId('ws-connection-modal')).toBeNull()
    // The non-modal banner is still shown — the connection is still down.
    expect(screen.getByTestId('ws-connection-banner')).toBeTruthy()
  })

  it('closes automatically when the stream comes back', () => {
    const { rerender } = render(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={makeSession({ id: 's1' })}
        messages={[]}
        streamStatus={'reconnecting'}
        streamReconnectAttempts={WS_RECONNECT_ALERT_THRESHOLD}
      />,
    )
    expect(screen.getByTestId('ws-connection-modal')).toBeTruthy()
    rerender(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={makeSession({ id: 's1' })}
        messages={[]}
        streamStatus={'live'}
        streamReconnectAttempts={0}
      />,
    )
    expect(screen.queryByTestId('ws-connection-modal')).toBeNull()
  })

  it('does not block the transcript from being read', () => {
    const messages: Message[] = [
      {
        id: 'm1',
        agentName: 'You',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ text: 'a message that must stay visible' }],
      },
    ]
    renderWith({ messages })
    expect(screen.getByTestId('ws-connection-modal')).toBeTruthy()
    expect(screen.getByText('a message that must stay visible')).toBeTruthy()
  })
})

// ── Scroll button no-op regression ───────────────────────────────────────
//
// When the user switches tabs and switches back, the data cache may have
// pinned entries for the original session. If loadLatest()/loadFromBeginning()
// finds the pinned entries are the same array reference as the current
// entries, dispatching would produce no observable change (React bails out
// on the same array). The hook reports `'unchanged'`, and the button scrolls
// directly instead of waiting for an effect that will never run.

describe('scroll button no-op after tab switch', () => {
  function makeMessages(prefix: string, count: number): Message[] {
    return Array.from({ length: count }, (_, i) => ({
      id: `${prefix}-m${i}`,
      entryId: `${prefix}-e${i}`,
      agentName: i % 2 === 0 ? 'You' : 'Assistant',
      agentStatus: 'completed' as const,
      timestamp: '2024-06-01 12:00:00',
      blocks: [{ id: `${prefix}-b${i}`, text: `Message ${i}` }],
      rawJson: '{}',
    }))
  }

  beforeEach(() => {
    vi.useFakeTimers()
    cleanup()
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  it('"Scroll to bottom" works after switching tabs and back (loadLatest no-op)', () => {
    const msgsA = makeMessages('a', 3)
    const msgsB = makeMessages('b', 5)
    const loadLatest = vi.fn(() => 'unchanged' as const) // pinned cache hit, same ref

    const scrollToSpy = vi.fn()
    const origScrollTo = Element.prototype.scrollTo
    Element.prototype.scrollTo = scrollToSpy as unknown as typeof Element.prototype.scrollTo

    try {
      const { rerender } = render(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgsA}
          loadLatest={loadLatest}
        />,
      )

      // Switch to session B
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's2' })}
            messages={msgsB}
            loadLatest={loadLatest}
          />,
        )
      })

      // Switch back to session A — SAME messages reference (pinned cache no-op)
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's1' })}
            messages={msgsA}
            loadLatest={loadLatest}
          />,
        )
      })

      // Clear scroll calls from session-switch effects
      scrollToSpy.mockClear()

      // Click "Scroll to bottom" — loadLatest is a no-op (same ref)
      act(() => {
        fireEvent.click(screen.getByLabelText('Scroll to bottom'))
      })

      // Flush requestAnimationFrame (the fallback scroll)
      act(() => {
        vi.advanceTimersByTime(16)
      })

      // The window is already at the end (`isViewingLatest` defaults to
      // true), so no fetch is needed and the button scrolls directly.
      expect(scrollToSpy).toHaveBeenCalled()
    } finally {
      Element.prototype.scrollTo = origScrollTo
    }
  })

  it('"Scroll to top" works after switching tabs and back (loadFromBeginning no-op)', () => {
    const msgsA = makeMessages('a', 3)
    const msgsB = makeMessages('b', 5)
    const loadFromBeginning = vi.fn(() => 'unchanged' as const) // pinned cache hit, same ref

    const scrollToSpy = vi.fn()
    const origScrollTo = Element.prototype.scrollTo
    Element.prototype.scrollTo = scrollToSpy as unknown as typeof Element.prototype.scrollTo

    try {
      const { rerender } = render(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgsA}
          hasMore={true}
          loadFromBeginning={loadFromBeginning}
        />,
      )

      // Switch to session B
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's2' })}
            messages={msgsB}
            hasMore={true}
            loadFromBeginning={loadFromBeginning}
          />,
        )
      })

      // Switch back to session A — SAME messages reference (pinned cache no-op)
      act(() => {
        rerender(
          <ChatArea
            selectedAgent={makeAgent()}
            selectedSession={makeSession({ id: 's1' })}
            messages={msgsA}
            hasMore={true}
            loadFromBeginning={loadFromBeginning}
          />,
        )
      })

      // Clear scroll calls from session-switch effects
      scrollToSpy.mockClear()

      // Click "Scroll to top" — loadFromBeginning is a no-op (same ref)
      act(() => {
        fireEvent.click(screen.getByLabelText('Scroll to top'))
      })

      // Flush requestAnimationFrame (the fallback scroll)
      act(() => {
        vi.advanceTimersByTime(16)
      })

      // The hook reported that no re-render will happen, so the button
      // applied the scroll directly.
      expect(loadFromBeginning).toHaveBeenCalledTimes(1)
      const topZeroCalls = scrollToSpy.mock.calls.filter(
        (args) => args[0] !== undefined && (args[0] as { top?: number }).top === 0,
      )
      expect(topZeroCalls.length).toBeGreaterThan(0)
    } finally {
      Element.prototype.scrollTo = origScrollTo
    }
  })
})

// ── Scroll-to-top failure mode and regression (window-derived state) ─────
//
// The reported bug: the client believed `hasMore:false` while the loaded
// slice started mid-transcript, so "Scroll to top" only scrolled the slice.
// `hasMore` is now derived from the loaded window's extent; these tests pin
// the button contract and the failure mode explicitly.

describe('ChatArea scroll-to-top with a window-derived hasMore', () => {
  function msgs(prefix: string, count: number): Message[] {
    return Array.from({ length: count }, (_, i) => ({
      id: `${prefix}-m${i}`,
      entryId: `${prefix}-e${i}`,
      agentName: i % 2 === 0 ? 'You' : 'Assistant',
      agentStatus: 'completed' as const,
      timestamp: '2024-06-01 12:00:00',
      blocks: [{ id: `${prefix}-b${i}`, text: `Message ${i}` }],
      rawJson: '{}',
    }))
  }

  const renderArea = (props: Record<string, unknown> = {}) =>
    render(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={makeSession({ id: 's1' })}
        messages={msgs('a', 3)}
        {...props}
      />,
    )

  let scrollToSpy: ReturnType<typeof vi.fn>
  let origScrollTo: typeof Element.prototype.scrollTo

  beforeEach(() => {
    scrollToSpy = vi.fn()
    origScrollTo = Element.prototype.scrollTo
    Element.prototype.scrollTo = scrollToSpy as unknown as typeof Element.prototype.scrollTo
  })

  afterEach(() => {
    Element.prototype.scrollTo = origScrollTo
    window.location.hash = ''
  })

  const topZeroCalls = () =>
    scrollToSpy.mock.calls.filter(
      (args) => args[0] !== undefined && (args[0] as { top?: number }).top === 0,
    )

  it('requests the beginning when the window is not at the start', () => {
    const loadFromBeginning = vi.fn(() => 'requested' as const)
    renderArea({ hasMore: true, loadFromBeginning })
    scrollToSpy.mockClear()
    act(() => { fireEvent.click(screen.getByLabelText('Scroll to top')) })
    expect(loadFromBeginning).toHaveBeenCalledTimes(1)
  })

  it('does not fetch when the window is already at the start', () => {
    // Failure-mode pin: this is the state the truncated backend produced
    // (`hasMore:false` mid-transcript). The client cannot fetch in that
    // state, which is why the backend fix must ship with this change.
    const loadFromBeginning = vi.fn(() => 'requested' as const)
    renderArea({ hasMore: false, loadFromBeginning })
    scrollToSpy.mockClear()
    act(() => { fireEvent.click(screen.getByLabelText('Scroll to top')) })
    expect(loadFromBeginning).not.toHaveBeenCalled()
    expect(topZeroCalls().length).toBeGreaterThan(0)
  })

  it('requests the beginning again after switching away and back', () => {
    const loadFromBeginning = vi.fn(() => 'requested' as const)
    const { rerender } = render(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={makeSession({ id: 's1' })}
        messages={msgs('a', 3)}
        hasMore={true}
        loadFromBeginning={loadFromBeginning}
      />,
    )
    act(() => { fireEvent.click(screen.getByLabelText('Scroll to top')) })
    expect(loadFromBeginning).toHaveBeenCalledTimes(1)

    act(() => {
      rerender(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's2' })}
          messages={msgs('b', 5)}
          hasMore={true}
          loadFromBeginning={loadFromBeginning}
        />,
      )
    })
    act(() => {
      rerender(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgs('a', 3)}
          hasMore={true}
          loadFromBeginning={loadFromBeginning}
        />,
      )
    })
    act(() => { fireEvent.click(screen.getByLabelText('Scroll to top')) })
    expect(loadFromBeginning).toHaveBeenCalledTimes(2)
  })

  it('works on a virtualized transcript (> 500 messages)', () => {
    const loadFromBeginning = vi.fn(() => 'unchanged' as const)
    renderArea({ messages: msgs('v', 501), hasMore: true, loadFromBeginning })
    scrollToSpy.mockClear()
    act(() => { fireEvent.click(screen.getByLabelText('Scroll to top')) })
    expect(topZeroCalls().length).toBeGreaterThan(0)
  })

  it('still scrolls to the top while a deep-link fragment is present', () => {
    window.location.hash = '#some-block'
    const loadFromBeginning = vi.fn(() => 'unchanged' as const)
    renderArea({ hasMore: true, loadFromBeginning })
    scrollToSpy.mockClear()
    act(() => { fireEvent.click(screen.getByLabelText('Scroll to top')) })
    expect(topZeroCalls().length).toBeGreaterThan(0)
  })

  it('applies the top scroll when the beginning chunk arrives', () => {
    const loadFromBeginning = vi.fn(() => 'requested' as const)
    const { rerender } = render(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={makeSession({ id: 's1' })}
        messages={msgs('a', 3)}
        hasMore={true}
        loadFromBeginning={loadFromBeginning}
      />,
    )
    act(() => { fireEvent.click(screen.getByLabelText('Scroll to top')) })
    expect(loadFromBeginning).toHaveBeenCalledTimes(1)
    scrollToSpy.mockClear()
    act(() => {
      rerender(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's1' })}
          messages={msgs('oldest', 3)}
          hasMore={false}
          loadFromBeginning={loadFromBeginning}
        />,
      )
    })
    expect(topZeroCalls().length).toBeGreaterThan(0)
  })

  it('does not auto-scroll on a session switch while a fragment is pinned', () => {
    window.location.hash = '#some-block'
    const loadFromBeginning = vi.fn(() => 'unchanged' as const)
    const { rerender } = render(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={makeSession({ id: 's1' })}
        messages={msgs('a', 3)}
        hasMore={true}
        loadFromBeginning={loadFromBeginning}
      />,
    )
    scrollToSpy.mockClear()
    act(() => {
      rerender(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's2' })}
          messages={msgs('b', 5)}
          hasMore={true}
          loadFromBeginning={loadFromBeginning}
        />,
      )
    })
    // Deep-link mode: the anchor wins over the session-switch follow.
    expect(scrollToSpy).not.toHaveBeenCalled()
    // An explicit click still scrolls.
    act(() => { fireEvent.click(screen.getByLabelText('Scroll to top')) })
    expect(topZeroCalls().length).toBeGreaterThan(0)
  })

  it('replaces a pending top intent with the bottom follow on a session switch', () => {
    const loadFromBeginning = vi.fn(() => 'requested' as const)
    const { container, rerender } = render(
      <ChatArea
        selectedAgent={makeAgent()}
        selectedSession={makeSession({ id: 's1' })}
        messages={msgs('a', 3)}
        hasMore={true}
        loadFromBeginning={loadFromBeginning}
      />,
    )
    act(() => { fireEvent.click(screen.getByLabelText('Scroll to top')) })
    const scroller = container.querySelector('.chat-scroll') as HTMLDivElement
    Object.defineProperty(scroller, 'scrollHeight', { value: 1000, configurable: true })
    Object.defineProperty(scroller, 'clientHeight', { value: 600, configurable: true })
    scrollToSpy.mockClear()
    act(() => {
      rerender(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's2' })}
          messages={msgs('b', 5)}
          hasMore={false}
        />,
      )
    })
    // The session-change render carries the previous session's messages
    // and intentionally does not scroll; the content arrives next.
    act(() => {
      rerender(
        <ChatArea
          selectedAgent={makeAgent()}
          selectedSession={makeSession({ id: 's2' })}
          messages={msgs('b', 5)}
          hasMore={false}
        />,
      )
    })
    const bottomCalls = scrollToSpy.mock.calls.filter(
      (args) => args[0] !== undefined && (args[0] as { top?: number }).top === 1000,
    )
    expect(bottomCalls.length).toBeGreaterThan(0)
    expect(topZeroCalls().length).toBe(0)
  })

  it('reaches index 0 on a virtualized transcript after the button scroll', async () => {
    const loadFromBeginning = vi.fn(() => 'unchanged' as const)
    const { container } = renderArea({
      messages: msgs('v', 501),
      hasMore: true,
      loadFromBeginning,
    })
    const scroller = container.querySelector('.chat-scroll') as HTMLDivElement
    scrollToSpy.mockClear()
    act(() => { fireEvent.click(screen.getByLabelText('Scroll to top')) })
    expect(topZeroCalls().length).toBeGreaterThan(0)
    // The mocked scrollTo does not move scrollTop; simulate the resulting
    // event so the virtual range recomputes.
    await act(async () => {
      scroller.scrollTop = 0
      scroller.dispatchEvent(new Event('scroll'))
      await new Promise((r) => setTimeout(r, 40))
    })
    expect(screen.getByText('Message 0')).toBeTruthy()
  })

  it('a disabled button cannot issue a second request while a chunk loads', () => {
    const loadFromBeginning = vi.fn(() => 'requested' as const)
    renderArea({ hasMore: true, loadingMore: true, loadFromBeginning })
    const btn = screen.getByLabelText('Scroll to top') as HTMLButtonElement
    expect(btn.disabled).toBe(true)
    act(() => { fireEvent.click(btn) })
    expect(loadFromBeginning).not.toHaveBeenCalled()
  })

  it('disables the buttons while a chunk is loading', () => {
    renderArea({ hasMore: true, loadingMore: true, loadFromBeginning: vi.fn() })
    expect((screen.getByLabelText('Scroll to top') as HTMLButtonElement).disabled).toBe(true)
    expect((screen.getByLabelText('Scroll to bottom') as HTMLButtonElement).disabled).toBe(true)
  })
})

// ── Transcript markdown view mode ─────────────────────────────────────────

describe('ChatArea — transcript markdown view toggle', () => {
  const TABLE_MD = '| File | Status |\n| --- | --- |\n| a.txt | ok |'

  function makeMarkdownMessages(): Message[] {
    return [
      {
        id: 'm1',
        entryId: 'e1',
        agentName: 'claude-sonnet-4-20250514',
        agentStatus: 'completed',
        timestamp: '2024-06-01 12:00:00',
        blocks: [{ id: 'b1', text: TABLE_MD }],
      },
    ]
  }

  beforeEach(() => {
    localStorage.clear()
  })

  it('defaults to rendered markdown — the table is real HTML', () => {
    const { container } = render(
      <ChatArea selectedAgent={makeAgent()} messages={makeMarkdownMessages()} />,
    )
    expect(container.querySelector('table')).toBeTruthy()
    expect(container.querySelector('[data-testid="msg-raw-text"]')).toBeNull()
  })

  it('honours a stored "raw" preference — the literal source, pipe table and all', () => {
    localStorage.setItem('seal.transcriptViewMode', 'raw')
    const { container } = render(
      <ChatArea selectedAgent={makeAgent()} messages={makeMarkdownMessages()} />,
    )
    const raw = container.querySelector('[data-testid="msg-raw-text"]')
    expect(raw).toBeTruthy()
    expect(raw!.textContent).toBe(TABLE_MD)
    expect(container.querySelector('table')).toBeNull()
  })

  it('switching to Rendered renders the markdown as HTML (real <table>)', () => {
    const { container } = render(
      <ChatArea selectedAgent={makeAgent()} messages={makeMarkdownMessages()} />,
    )
    // Leave the rendered default first, so the assertion exercises a real
    // transition rather than a no-op click on the active mode.
    fireEvent.click(screen.getByRole('button', { name: 'Raw' }))
    expect(container.querySelector('table')).toBeNull()
    fireEvent.click(screen.getByRole('button', { name: 'Rendered' }))
    const table = container.querySelector('table')
    expect(table).toBeTruthy()
    expect(container.querySelectorAll('tbody td')[0]!.textContent).toBe('a.txt')
    expect(container.querySelector('[data-testid="msg-raw-text"]')).toBeNull()
  })

  it('switching back to Raw restores the source text', () => {
    const { container } = render(
      <ChatArea selectedAgent={makeAgent()} messages={makeMarkdownMessages()} />,
    )
    fireEvent.click(screen.getByRole('button', { name: 'Rendered' }))
    expect(container.querySelector('table')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Raw' }))
    expect(container.querySelector('table')).toBeNull()
    expect(container.querySelector('[data-testid="msg-raw-text"]')!.textContent).toBe(TABLE_MD)
  })

  it('marks the active mode with aria-pressed', () => {
    render(<ChatArea selectedAgent={makeAgent()} messages={makeMarkdownMessages()} />)
    expect(screen.getByRole('button', { name: 'Raw' }).getAttribute('aria-pressed')).toBe('false')
    expect(screen.getByRole('button', { name: 'Rendered' }).getAttribute('aria-pressed')).toBe('true')
    fireEvent.click(screen.getByRole('button', { name: 'Raw' }))
    expect(screen.getByRole('button', { name: 'Raw' }).getAttribute('aria-pressed')).toBe('true')
    expect(screen.getByRole('button', { name: 'Rendered' }).getAttribute('aria-pressed')).toBe('false')
  })

  it('persists the choice so it survives a reload', () => {
    render(<ChatArea selectedAgent={makeAgent()} messages={makeMarkdownMessages()} />)
    // Persist the non-default mode, so the reload assertion proves the stored
    // preference wins over the default.
    fireEvent.click(screen.getByRole('button', { name: 'Raw' }))
    expect(localStorage.getItem('seal.transcriptViewMode')).toBe('raw')

    // Remount: the stored preference is picked up on first render.
    cleanup()
    const { container } = render(
      <ChatArea selectedAgent={makeAgent()} messages={makeMarkdownMessages()} />,
    )
    expect(container.querySelector('table')).toBeNull()
    expect(container.querySelector('[data-testid="msg-raw-text"]')).toBeTruthy()
  })

  it('does not render the toggle when there is no transcript', () => {
    render(<ChatArea selectedAgent={makeAgent()} messages={[]} />)
    expect(screen.queryByRole('button', { name: 'Rendered' })).toBeNull()
  })

  it('does not alter tool-call result rendering', () => {
    const messages: Message[] = [{
      id: 'm1',
      entryId: 'e1',
      agentName: 'claude-sonnet-4-20250514',
      agentStatus: 'completed',
      timestamp: '2024-06-01 12:00:00',
      blocks: [{
        id: 'b1',
        toolCall: {
          id: 'tool-1',
          name: 'shell',
          input: { command: 'ls' },
          result: '| not | a | table |',
          resultIsError: false,
        },
      }],
    }]
    const { container } = render(
      <ChatArea selectedAgent={makeAgent()} messages={messages} />,
    )
    fireEvent.click(screen.getByRole('button', { name: 'Rendered' }))
    // The tool-call block is payload data, not prose: no markdown body is
    // created for it, so nothing in its input/result is reinterpreted.
    expect(container.querySelectorAll('.md-body')).toHaveLength(0)
    expect(container.querySelector('table')).toBeNull()
    expect(screen.getByText('shell')).toBeTruthy()
  })
})
