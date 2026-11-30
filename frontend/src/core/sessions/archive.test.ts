import type { Result } from '../api/client'
import type { HttpRequest, Ports } from '../ports'
import { createArchive, putArchived } from './archive'

function setup() {
  const calls: boolean[] = []
  let finish!: (r: Result<unknown>) => void
  const archive = createArchive((to) => { calls.push(to); return new Promise((r) => (finish = r)) })
  return { archive, calls, finish: (r: Result<unknown>) => finish(r) }
}
const tick = () => new Promise((r) => setTimeout(r))

it('shows the change once Seal took it, until the list agrees; not before', async () => {
  const { archive, calls, finish } = setup()
  expect(archive.shown(false)).toBe(false)
  void archive.set(true)
  void archive.set(true)
  expect(calls).toEqual([true])
  expect(archive.shown(false)).toBe(false)
  finish({ ok: true, value: { ok: true } })
  await tick()
  expect(archive.shown(false)).toBe(true)
  archive.listed(true)
  expect(archive.get().phase).toBe('idle')
  // Restored in another tab: the list is followed again.
  expect(archive.shown(false)).toBe(false)
})

it('a refused or unanswered request leaves the listed state and says why', async () => {
  const { archive, finish } = setup()
  const r = archive.set(true)
  finish({ ok: false, error: { kind: 'refused', status: 404, message: 'session not found' } })
  expect((await r).phase).toBe('refused')
  expect(archive.shown(false)).toBe(false)
  const again = archive.set(true)
  finish({ ok: false, error: { kind: 'unknown', message: 'No answer in time.' } })
  expect(await again).toMatchObject({ phase: 'unknown', to: true })
  expect(archive.shown(false)).toBe(false)
})

it("archiving also closes the session's own tab, found by its id; restoring touches no tab", async () => {
  const seen: string[] = []
  const ports = {
    clock: { now: () => 0, setTimer: () => () => {} },
    http: async (req: HttpRequest) => {
      seen.push(`${req.method} ${req.path}`)
      if (req.path === '/api/tabs') return { status: 200, body: [{ index: 0, session_id: 'other' }, { index: 1, session_id: 's1' }] }
      return { status: req.path.endsWith('/close') ? 204 : 200, body: req.path.endsWith('/close') ? null : { ok: true } }
    },
  } as unknown as Ports
  expect((await putArchived(ports, 's1', true)).ok).toBe(true)
  expect(seen).toEqual(['PUT /api/sessions/s1/archived', 'GET /api/tabs', 'POST /api/tabs/1/close'])
  seen.length = 0
  await putArchived(ports, 's1', false)
  expect(seen).toEqual(['PUT /api/sessions/s1/archived'])
})
