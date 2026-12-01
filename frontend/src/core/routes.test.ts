import { currentAppSession, format, parse, type Route } from './routes'

it('each route survives a trip to its path and back', () => {
  const routes: Route[] = [
    { page: 'start' },
    { page: 'session', id: '20261130-183333-627' },
    { page: 'session', id: 'a/b c' },
    { page: 'fork', id: 'a/b c', at: 12 },
    { page: 'automation' },
    { page: 'automation', section: 'channels' },
    { page: 'automation', section: 'schedules', runsOf: 'nightly' },
    { page: 'automation', section: 'schedules', runsOf: 'a/b c' },
    { page: 'settings' },
    { page: 'settings', section: 'repositories' },
    { page: 'problems' },
    { page: 'problems', section: 'health' },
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
  for (const p of ['/nope', '/sessions', '/sessions/a/b', '/sessions/a/fork/x', '/sessions/a/fork/-1', '/sessions/a/fork/1.5', '/settings/unknown', '/sessions/%E0%A4%A', '/tab/3']) {
  for (const p of ['/nope', '/sessions', '/sessions/a/b', '/settings/unknown', '/sessions/%E0%A4%A', '/tab/3', '/automation/schedules/x', '/automation/channels/x/runs']) {
    expect(parse(p)).toEqual({ page: 'start' })
  }
})

it("today's app opens a session at its own address, and the link switches to it", () => {
  expect(currentAppSession('20261130-221508-338')).toBe('/session/20261130-221508-338?ui=old')
  expect(currentAppSession('a b/c')).toBe('/session/a%20b%2Fc?ui=old')
  expect(parse(currentAppSession('a b/c').split('?')[0]!)).toEqual({ page: 'session', id: 'a b/c' })
})
