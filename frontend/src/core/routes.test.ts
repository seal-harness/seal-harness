import { format, normalAddress, parse, sessionsReturn, showsSessions, type Route } from './routes'

it('each route survives a trip to its path and back', () => {
  const routes: Route[] = [
    { page: 'start' },
    { page: 'session', id: '20261130-183333-627' },
    { page: 'session', id: 'a/b c' },
    { page: 'fork', id: 'a/b c', at: 12 },
    { page: 'automation' },
    { page: 'automation', section: 'channels' },
    { page: 'settings' },
    { page: 'settings', section: 'repositories' },
    { page: 'settings', section: 'appearance' },
    { page: 'settings', section: 'context' },
    { page: 'status' },
    { page: 'machines' },
    { page: 'files' },
    { page: 'files', path: '/' },
    { page: 'files', path: '/home/user/repo/README.md' },
    { page: 'files', path: '/tmp/a b/50% #1?.txt' },
    { page: 'harness', index: 0 },
    { page: 'harness', index: 12 },
    { page: 'tab', index: 3 },
  ]
  for (const r of routes) expect(parse(format(r))).toEqual(r)
})

it("today's paths lead to their new place", () => {
  expect(format(parse('/session/abc'))).toBe('/sessions/abc')
  expect(format(parse('/agents'))).toBe('/settings/agents')
  expect(format(parse('/repos'))).toBe('/settings/repositories')
  expect(format(parse('/cron'))).toBe('/automation/schedules')
  expect(format(parse('/channels/telegram'))).toBe('/automation/channels')
  expect(format(parse('/machines/linux-builder'))).toBe('/machines')
})

it('unknown or broken paths lead to the start page', () => {
  for (const p of ['/nope', '/sessions', '/sessions/a/b', '/sessions/a/fork/x', '/sessions/a/fork/-1', '/sessions/a/fork/1.5', '/settings/unknown', '/sessions/%E0%A4%A', '/tab/x', '/tab/1/2', '/sessions/harness/x', '/automation/schedules/x', '/automation/channels/x/runs']) {
    expect(parse(p)).toEqual({ page: 'start' })
  }
})

it('the files page keeps its absolute path in the query, never in the address path', () => {
  expect(format({ page: 'files' })).toBe('/files')
  expect(format({ page: 'files', path: '/' })).toBe('/files?path=%2F')
  expect(format({ page: 'files', path: '/home/user/a b' })).toBe('/files?path=%2Fhome%2Fuser%2Fa+b')
  expect(format({ page: 'files', path: '/home/u/.ssh' })).toBe('/files?path=%2Fhome%2Fu%2F.ssh')
  expect(parse('/files', '?path=%2Fhome%2Fuser%2Fa+b')).toEqual({ page: 'files', path: '/home/user/a b' })
  expect(parse('/files', '?path=//home///user/')).toEqual({ page: 'files', path: '/home/user' })
  expect(parse('/files', '?path=/')).toEqual({ page: 'files', path: '/' })
})

it('a files address with the path in its segments still leads there', () => {
  expect(parse('/files/home/user/a%20b')).toEqual({ page: 'files', path: '/home/user/a b' })
  expect(parse('/files/home/user/a%20b/')).toEqual({ page: 'files', path: '/home/user/a b' })
  expect(parse('/files/')).toEqual({ page: 'files', path: '/' })
})

it('the address is rewritten to the route’s own, keeping other query words and moving a files path into the query', () => {
  expect(normalAddress({ page: 'files', path: '/home/u/.ssh' }, '/files/home/u/.ssh/', '?x=1')).toBe('/files?x=1&path=%2Fhome%2Fu%2F.ssh')
  expect(normalAddress({ page: 'files', path: '/srv' }, '/files', '?path=/srv')).toBe('/files?path=%2Fsrv')
  expect(normalAddress({ page: 'files', path: '/srv' }, '/files', '?path=%2Fsrv')).toBeNull()
  expect(normalAddress({ page: 'files' }, '/files', '?path=/a/../b&x=1')).toBe('/files?x=1')
  expect(normalAddress({ page: 'settings', section: 'agents' }, '/agents', '?x=1')).toBe('/settings/agents?x=1')
  expect(normalAddress({ page: 'start' }, '/', '?x=1')).toBeNull()
})

it('a files address that would climb, or hides a slash in a segment, opens the home folder', () => {
  for (const p of ['/files/home/../etc', '/files/./x', '/files/a/%2e%2e/b', '/files/a%2Fb', '/files/a%00b', '/files/%E0%A4%A']) {
    expect(parse(p)).toEqual({ page: 'files' })
  }
})

it("today's files address, with the path in the query, leads to the same place", () => {
  expect(parse('/files', '?path=%2Fhome%2Fuser%2Fnotes.md')).toEqual({ page: 'files', path: '/home/user/notes.md' })
  expect(parse('/files', '?x=1&path=/srv')).toEqual({ page: 'files', path: '/srv' })
  expect(parse('/files', '?path=relative')).toEqual({ page: 'files' })
  expect(parse('/files', '?path=/a/../b')).toEqual({ page: 'files' })
})

it('the session list shows only on the start, session and fork pages', () => {
  const shown: Route[] = [{ page: 'start' }, { page: 'session', id: 'a' }, { page: 'fork', id: 'a', at: 2 }]
  const hidden: Route[] = [
    { page: 'settings' }, { page: 'settings', section: 'providers' },
    { page: 'automation' }, { page: 'automation', section: 'channels' },
    { page: 'files' }, { page: 'status' }, { page: 'machines' },
  ]
  for (const r of shown) expect(showsSessions(r)).toBe(true)
  for (const r of hidden) expect(showsSessions(r)).toBe(false)
})

it("today's tab and harness addresses lead to the harness pages, under Sessions", () => {
  expect(parse('/tab/3')).toEqual({ page: 'tab', index: 3 })
  expect(format(parse('/harness/2'))).toBe('/sessions/harness/2')
  expect(showsSessions({ page: 'harness', index: 0 })).toBe(true)
  expect(showsSessions({ page: 'tab', index: 0 })).toBe(true)
  // A session may be named "harness".
  expect(parse('/sessions/harness')).toEqual({ page: 'session', id: 'harness' })
})

it('the Sessions area returns to the session that was open last', () => {
  const start: Route = { page: 'start' }
  const open: Route = { page: 'session', id: 's1' }
  const files: Route = { page: 'files' }
  expect(sessionsReturn(start, open)).toEqual(open)
  expect(sessionsReturn(open, files)).toEqual(open)
  expect(sessionsReturn(open, { page: 'settings', section: 'access' })).toEqual(open)
  expect(sessionsReturn(open, start)).toEqual(start)
  expect(sessionsReturn(open, { page: 'fork', id: 's1', at: 3 })).toEqual({ page: 'fork', id: 's1', at: 3 })
})

it('a sub-agent page round-trips, and keeps both ids distinct', () => {
  const r: Route = { page: 'child', id: 'parent-1', child: 'w-8c1e' }
  const address = format(r)
  expect(address).toBe('/sessions/parent-1/subagents/w-8c1e')
  expect(parse(address)).toEqual(r)
})

it('a sub-agent page refuses a missing or malformed half', () => {
  for (const p of ['/sessions/a/subagents', '/sessions/a/subagents/', '/sessions/a/subagents/b/c', '/sessions/%E0%A4%A/subagents/x']) {
    expect(parse(p)).not.toMatchObject({ page: 'child' })
  }
})
