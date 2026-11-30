import type { Result } from '../api/client'
import { createDownload } from './download'

function saver() {
  const calls: { path: string; done: (r: Result<{ truncated: boolean }>) => void }[] = []
  const save = (path: string) => new Promise<Result<{ truncated: boolean }>>((done) => calls.push({ path, done }))
  return { calls, save }
}
const tick = () => new Promise((r) => setTimeout(r, 0))

it('two clicks start one download', async () => {
  const s = saver()
  const d = createDownload(s.save)
  void d.start('/w/s1/a.txt')
  void d.start('/w/s1/a.txt')
  expect(s.calls).toHaveLength(1)
  expect(d.get()).toEqual({ phase: 'pending', path: '/w/s1/a.txt' })
  s.calls[0]!.done({ ok: true, value: { truncated: false } })
  await tick()
  expect(d.get()).toEqual({ phase: 'done', path: '/w/s1/a.txt', truncated: false })
})

it('a failed download says it failed, never done', async () => {
  const s = saver()
  const d = createDownload(s.save)
  void d.start('/w/s1/a.txt')
  s.calls[0]!.done({ ok: false, error: { kind: 'refused', status: 403, message: 'permission denied' } })
  await tick()
  expect(d.get()).toEqual({ phase: 'failed', path: '/w/s1/a.txt', message: 'permission denied' })
})

it('a file cut off by the gateway is reported as only partly saved', async () => {
  const s = saver()
  const d = createDownload(s.save)
  void d.start('/w/s1/big.bin')
  s.calls[0]!.done({ ok: true, value: { truncated: true } })
  await tick()
  expect(d.get()).toMatchObject({ phase: 'done', truncated: true })
})
