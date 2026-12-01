import { currentAppSession, format, parse, type Route } from './routes'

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
    { page: 'health' },
    { page: 'files' },
    { page: 'files', path: '/' },
    { page: 'files', path: '/home/rs/repo/README.md' },
    { page: 'files', path: '/tmp/a b/50% #1?.txt' },
  ]
  for (const r of routes) expect(parse(format(r))).toEqual(r)
})

it("today's paths lead to their new place", () => {
  expect(format(parse('/session/abc'))).toBe('/sessions/abc')
  expect(format(parse('/agents'))).toBe('/settings/agents')
  expect(format(parse('/repos'))).toBe('/settings/repositories')
  expect(format(parse('/cron'))).toBe('/automation/schedules')
  expect(format(parse('/channels/telegram'))).toBe('/automation/channels')
})

it('unknown or broken paths lead to the start page', () => {
  for (const p of ['/nope', '/sessions', '/sessions/a/b', '/sessions/a/fork/x', '/sessions/a/fork/-1', '/sessions/a/fork/1.5', '/settings/unknown', '/sessions/%E0%A4%A', '/tab/3', '/automation/schedules/x', '/automation/channels/x/runs']) {
    expect(parse(p)).toEqual({ page: 'start' })
  }
})

it("today's app opens a session at its own address, and the link switches to it", () => {
  expect(currentAppSession('20261130-221508-338')).toBe('/session/20261130-221508-338?ui=old')
  expect(currentAppSession('a b/c')).toBe('/session/a%20b%2Fc?ui=old')
  expect(parse(currentAppSession('a b/c').split('?')[0]!)).toEqual({ page: 'session', id: 'a b/c' })
})

it('the files page holds an absolute path in its address, one segment at a time', () => {
  expect(format({ page: 'files' })).toBe('/files')
  expect(format({ page: 'files', path: '/' })).toBe('/files/')
  expect(format({ page: 'files', path: '/home/rs/a b' })).toBe('/files/home/rs/a%20b/')
  expect(format({ page: 'files', path: '/srv/logo.png' })).toBe('/files/srv/logo.png/')
  expect(parse('/files/home/rs/a%20b')).toEqual({ page: 'files', path: '/home/rs/a b' })
  expect(parse('/files/home/rs/a%20b/')).toEqual({ page: 'files', path: '/home/rs/a b' })
  expect(parse('/files//home///rs/')).toEqual({ page: 'files', path: '/home/rs' })
})

it('a files address that would climb, or hides a slash in a segment, opens the home folder', () => {
  for (const p of ['/files/home/../etc', '/files/./x', '/files/a/%2e%2e/b', '/files/a%2Fb', '/files/a%00b', '/files/%E0%A4%A']) {
    expect(parse(p)).toEqual({ page: 'files' })
  }
})

it("today's files address, with the path in the query, leads to the same place", () => {
  expect(parse('/files', '?path=%2Fhome%2Frs%2Fnotes.md')).toEqual({ page: 'files', path: '/home/rs/notes.md' })
  expect(parse('/files', '?ui=new&path=/srv')).toEqual({ page: 'files', path: '/srv' })
  expect(parse('/files', '?path=relative')).toEqual({ page: 'files' })
  expect(parse('/files', '?path=/a/../b')).toEqual({ page: 'files' })
})
