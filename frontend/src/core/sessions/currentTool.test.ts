import type { LiveConnection } from '../stream/live'
import type { Frame } from '../wire/stream'
import { followCurrentTool, toolLabel } from './currentTool'

it('names a tool by its most telling input', () => {
  expect(toolLabel('SHELL_EXEC', '{"command":"make lint","timeout":60}')).toBe('SHELL_EXEC: make lint')
  expect(toolLabel('FILE_READ', '{"path":"src/Main.hs"}')).toBe('FILE_READ: src/Main.hs')
  expect(toolLabel('WEB_FETCH', 'not json')).toBe('WEB_FETCH: not json')
  expect(toolLabel('SESSION_LIST', '{}')).toBe('SESSION_LIST')
  expect(toolLabel('SHELL_EXEC', JSON.stringify({ command: 'x'.repeat(150) }))).toBe(`SHELL_EXEC: ${'x'.repeat(100)}…`)
})

it('never shows the input of a tool that handles secrets', () => {
  expect(toolLabel('SECRET_MANAGE', '{"name":"token","value":"hunter2"}')).toBe('SECRET_MANAGE')
})

it('follows the tool the session runs now, until its turn ends', () => {
  let push!: (f: Frame) => void
  const live = { onFrame: (fn: (f: Frame) => void) => ((push = fn), () => {}) } as unknown as LiveConnection
  const tool = followCurrentTool(live, 's1')
  const off = tool.follow()
  expect(tool.get()).toBeNull()
  push({ type: 'activity', sessionId: 's2', activity: { kind: 'tool-call', tool: 'OTHER', input: '{}' } })
  expect(tool.get()).toBeNull()
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'tool-call', tool: 'SHELL_EXEC', input: '{"command":"make lint"}' } })
  expect(tool.get()).toBe('SHELL_EXEC: make lint')
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'turn', turnId: 't', state: 'ended', outcome: 'completed' } })
  expect(tool.get()).toBeNull()
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'tool-call', tool: 'A', input: '{}' } })
  push({ type: 'activity', sessionId: 's1', activity: { kind: 'turn', turnId: 't2', state: 'starting', outcome: null } })
  expect(tool.get()).toBeNull()
  off()
})
