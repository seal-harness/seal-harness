import type { Result } from '../api/client'
import type { HttpRequest, Ports } from '../ports'
import { setArchived } from '../api/sessions'
import { createArchive } from './archive'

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

it("archiving is one request: Seal closes the session's tab itself, and its answer is the outcome", async () => {
  const seen: string[] = []
  const ports = {
    clock: { now: () => 0, setTimer: () => () => {} },
    http: async (req: HttpRequest) => {
      seen.push(`${req.method} ${req.path}`)
      return req.path === '/api/tabs' ? { status: 500, body: { error: 'tabs unavailable' } } : { status: 200, body: { ok: true } }
    },
  } as unknown as Ports
  const archive = createArchive((to) => setArchived(ports, 's1', to))
  expect(await archive.set(true)).toEqual({ phase: 'done', to: true })
  expect(archive.shown(false)).toBe(true)
  expect(seen).toEqual(['PUT /api/sessions/s1/archived'])
})
