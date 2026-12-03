import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import type { Frame } from '../wire/stream'
import { openFilesPanel } from './panel'

const ROOT = '/w/s1'
const entry = (name: string, more: object = {}) => ({ name, isDir: false, isSymlink: false, size: 10, mtime: null, ...more })
const listing = (path: string, entries: object[]) => ({ path, entries, truncated: false, warning: null })

/** Fake gateway: each request waits until the test answers it. */
function setup() {
  const f = createFakePorts()
  const pending: { req: HttpRequest; answer: (r: HttpResponse) => void }[] = []
  f.ports.http = (req) => new Promise((answer) => pending.push({ req, answer }))
  const frameFns: ((fr: Frame) => void)[] = []
  const live = { onFrame: (fn: (fr: Frame) => void) => (frameFns.push(fn), () => {}) }
  const answer = async (match: string, status: number, body: unknown) => {
    const i = pending.findIndex((p) => decodeURIComponent(p.req.path).includes(match))
    if (i < 0) throw new Error(`no request for ${match}: ${pending.map((p) => p.req.path).join(', ')}`)
    pending.splice(i, 1)[0]!.answer({ status, body })
    await new Promise((r) => setTimeout(r, 0))
  }
  return { ...f, pending, answer, push: (fr: Frame) => frameFns.forEach((fn) => fn(fr)), live }
}

async function opened() {
  const t = setup()
  const panel = openFilesPanel(t.ports, 's1')
  panel.watch(t.live)
  await t.answer('/workdir', 200, { path: ROOT })
  return { ...t, panel }
}

it('lists the session folder, folders first; a first folder that fails says so instead of loading forever', async () => {
  const t = await opened()
  expect(t.panel.get().folder).toMatchObject({ phase: 'loading', path: ROOT })
  await t.answer(`/api/files?path=${ROOT}`, 500, { error: 'I/O error: boom' })
  expect(t.panel.get().folder).toMatchObject({ phase: 'failed', path: ROOT })
  t.panel.refresh()
  await t.answer(`/api/files?path=${ROOT}`, 200, listing(ROOT, [entry('b.txt'), entry('src', { isDir: true }), entry('a.txt')]))
  const folder = t.panel.get().folder
  expect(folder?.phase === 'ready' && folder.entries.map((e) => e.name)).toEqual(['src', 'a.txt', 'b.txt'])
})

it('a working copy that does not exist yet is its own state, not a failure', async () => {
  const t = await opened()
  await t.answer(`/api/files?path=${ROOT}`, 404, { error: 'path not found' })
  expect(t.panel.get().folder).toMatchObject({ phase: 'missing' })
})

it('a late answer for an earlier folder never replaces the folder now open', async () => {
  const t = await opened()
  await t.answer(`/api/files?path=${ROOT}`, 200, listing(ROOT, [entry('src', { isDir: true }), entry('docs', { isDir: true })]))
  t.panel.openFolder(`${ROOT}/src`)
  t.panel.openFolder(`${ROOT}/docs`)
  await t.answer(`path=${ROOT}/docs`, 200, listing(`${ROOT}/docs`, [entry('guide.md')]))
  await t.answer(`path=${ROOT}/src`, 200, listing(`${ROOT}/src`, [entry('Main.hs')]))
  const folder = t.panel.get().folder
  expect(folder?.path).toBe(`${ROOT}/docs`)
  expect(folder?.phase === 'ready' && folder.entries.map((e) => e.name)).toEqual(['guide.md'])
})

it('never asks for a path outside the session folder, and offers no entry that leads out', async () => {
  const t = await opened()
  await t.answer(`/api/files?path=${ROOT}`, 200, listing(ROOT, [entry('..', { isDir: true }), entry('a/b'), entry('link', { isSymlink: true }), entry('ok.txt')]))
  const folder = t.panel.get().folder
  expect(folder?.phase === 'ready' && folder.entries.map((e) => e.name)).toEqual(['link', 'ok.txt'])
  const before = t.pending.length
  t.panel.openFolder('/etc')
  t.panel.openFolder(`${ROOT}/../s2`)
  t.panel.openFile('link')
  t.panel.openFile('../secret')
  expect(t.pending.length).toBe(before)
  expect(t.panel.get().folder?.path).toBe(ROOT)
})

it('shows a file as text; a late answer for an earlier file is ignored', async () => {
  const t = await opened()
  await t.answer(`/api/files?path=${ROOT}`, 200, listing(ROOT, [entry('a.txt'), entry('b.txt')]))
  t.panel.openFile('a.txt')
  t.panel.openFile('b.txt')
  const text = (path: string, content: string) => ({ path, content, truncated: false, linesRead: 1, isBinary: false })
  await t.answer(`content?path=${ROOT}/b.txt`, 200, text(`${ROOT}/b.txt`, 'bee'))
  await t.answer(`content?path=${ROOT}/a.txt`, 200, text(`${ROOT}/a.txt`, 'ay'))
  expect(t.panel.get().file).toMatchObject({ phase: 'ready', path: `${ROOT}/b.txt`, text: { content: 'bee' } })
})

it('a step run by the agent marks the listing as maybe out of date until it is loaded again', async () => {
  const t = await opened()
  await t.answer(`/api/files?path=${ROOT}`, 200, listing(ROOT, []))
  expect(t.panel.get().stale).toBe(false)
  t.push({ type: 'activity', sessionId: 'other', activity: { kind: 'tool-call', tool: 'shell', input: '' } })
  expect(t.panel.get().stale).toBe(false)
  t.push({ type: 'activity', sessionId: 's1', activity: { kind: 'tool-call', tool: 'shell', input: 'touch x' } })
  expect(t.panel.get().stale).toBe(true)
  t.panel.refresh()
  await t.answer(`/api/files?path=${ROOT}`, 200, listing(ROOT, [entry('x')]))
  expect(t.panel.get().stale).toBe(false)
})

it("never shows the gateway's own error text; failures are worded like the Files page", async () => {
  const raw = 'exec error: Host key verification failed for /home/u/.ssh/known_hosts'
  const t = setup()
  const panel = openFilesPanel(t.ports, 's1')
  await t.answer('/workdir', 500, { error: raw })
  const root = panel.get().root
  expect(root.phase === 'failed' && root.message).toBe("Seal couldn't read this (server error 500).")

  const u = await opened()
  await u.answer(`/api/files?path=${ROOT}`, 500, { error: raw })
  const folder = u.panel.get().folder
  expect(folder?.phase === 'failed' && folder.message).toBe("Seal couldn't read this (server error 500).")
  u.panel.refresh()
  await u.answer(`/api/files?path=${ROOT}`, 200, listing(ROOT, [entry('a.txt'), entry('.ssh', { isDir: true })]))
  u.panel.openFile('a.txt')
  await u.answer(`/api/files/content?path=${ROOT}/a.txt`, 500, { error: raw })
  const file = u.panel.get().file
  expect(file?.phase === 'failed' && file.message).toBe("Seal couldn't read this (server error 500).")
  u.panel.openFolder(`${ROOT}/.ssh`)
  await u.answer(`/api/files?path=${ROOT}/.ssh`, 403, { error: 'blocked_path' })
  const blocked = u.panel.get().folder
  expect(blocked?.phase === 'failed' && blocked.message).toBe("Seal doesn't show this location.")
  expect(JSON.stringify(u.panel.get())).not.toContain('known_hosts')
})
