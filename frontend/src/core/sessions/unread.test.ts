import { createFakePorts } from '../connection/fakePorts'
import type { SessionInfo } from '../wire/session'
import { createLastSeen } from './lastSeen'
import { createUnread } from './unread'

const START = Date.parse('2026-12-01T10:00:00Z')

function setup(shown = new Set<string>()) {
  const f = createFakePorts()
  f.advance(START - f.ports.clock.now())
  const seen = createLastSeen(f.ports.sharedStore)
  const unread = createUnread(f.ports.sharedStore, f.ports.clock.now, seen, (id) => shown.has(id))
  return { ...f, seen, unread }
}

const at = (minutes: number) => new Date(START + minutes * 60_000).toISOString()

const session = (id: string, lastEntryId: string | null, lastEntryAt: string | null = at(5)): SessionInfo => ({
  id, agent: null, model: 'm', runtime: 'r', channel: null, channelUserId: null, repoUrl: null,
  description: id, autoSummary: null, firstMessageSnippet: null, createdAt: at(-60), lastActive: lastEntryAt ?? at(-60),
  tokensUsed: null, tokensTotal: null, lastEntryId, lastEntryAt, mark: 'active',
})

it('a session is unread while its newest entry is newer than the one last seen here', () => {
  const { seen, unread } = setup()
  seen.markSeen('a', '3')
  expect(unread.isUnread(session('a', '3'))).toBe(false)
  expect(unread.isUnread(session('a', '7'))).toBe(true)
  seen.markSeen('a', '7')
  expect(unread.isUnread(session('a', '7'))).toBe(false)
})

it('a turn that ended while no tab was open is noticed from the list alone', () => {
  const { ports, seen } = setup()
  seen.markSeen('a', '3')
  // A new tab later: it saw nothing of the stream, only the list says the session moved on.
  const later = createUnread(ports.sharedStore, ports.clock.now, createLastSeen(ports.sharedStore), () => false)
  expect(later.isUnread(session('a', '5'))).toBe(true)
})

it('entries are compared by position, so an older newest entry is not unread', () => {
  const { seen, unread } = setup()
  // The transcript can mark an entry the list does not count, e.g. a step after the reply.
  seen.markSeen('a', '9')
  expect(unread.isUnread(session('a', '8'))).toBe(false)
  // A failure entry has an id of its own kind: any other newest entry is news.
  seen.markSeen('b', '4')
  expect(unread.isUnread(session('b', 'h-0a1b'))).toBe(true)
  seen.markSeen('b', 'h-0a1b')
  expect(unread.isUnread(session('b', 'h-0a1b'))).toBe(false)
})

it('the session shown now, and one with no entries, is never unread', () => {
  const { unread } = setup(new Set(['open']))
  expect(unread.isUnread(session('open', '5'))).toBe(false)
  expect(unread.isUnread(session('empty', null, null))).toBe(false)
})

it('a session never seen here is unread only for entries since this browser started keeping track', () => {
  const { ports, unread, advance } = setup()
  expect(unread.isUnread(session('old', '5', at(-1)))).toBe(false)
  expect(unread.isUnread(session('new', '5', at(1)))).toBe(true)
  advance(60 * 60_000)
  // The starting point is kept, so a reload does not forget what came after it.
  const again = createUnread(ports.sharedStore, ports.clock.now, createLastSeen(ports.sharedStore), () => false)
  expect(again.isUnread(session('new', '5', at(1)))).toBe(true)
})

it('tells its subscribers when what was seen changes', () => {
  const { seen, unread } = setup()
  let told = 0
  unread.subscribe(() => told++)
  seen.markSeen('a', '1')
  expect(told).toBe(1)
})
