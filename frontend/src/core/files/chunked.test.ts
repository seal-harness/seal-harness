import { createHash } from 'node:crypto'
import type { HttpRequest } from '../ports'
import { createFakePorts } from '../connection/fakePorts'
import { announceDownload, createChunkedDownload, describeDownload, DOWNLOAD_CONFIRM_BYTES, needsConfirm } from './chunked'

const sha = (s: string) => createHash('sha256').update(s).digest('hex')
const hashBlob = async (b: Blob) => sha(await b.text())

/** A gateway holding one file, cut into chunks of `chunkSize`; each test can break it. */
function gateway(content: string, chunkSize = 4, size = content.length) {
  const f = createFakePorts()
  const asked: number[] = []
  const chunkCount = Math.ceil(size / chunkSize)
  let chunk = (i: number): { status: number; text: string; sha?: string | null } => {
    const text = content.slice(i * chunkSize, (i + 1) * chunkSize)
    return { status: 200, text, sha: sha(text) }
  }
  f.answerHttp((req: HttpRequest) => req.path.startsWith('/api/files/download/manifest')
    ? { status: 200, body: { path: '/srv/data.bin', size, mtimeEpoch: 1700000000, chunkSize, chunkCount } }
    : { status: 404, body: { error: 'path not found' } })
  f.ports.httpFile = async (req) => {
    f.requests.push(req)
    const i = Number(new URL(req.path, 'http://x').searchParams.get('index'))
    asked.push(i)
    const c = chunk(i)
    if (c.status === 0) throw new TypeError('network')
    const headers: Record<string, string> = c.sha === null ? {} : { 'x-chunk-sha256': c.sha ?? sha(c.text) }
    return { status: c.status, headers, bytes: new Blob([c.status < 400 ? c.text : '{"error":"no"}']) }
  }
  const files: { name: string; bytes: Blob }[] = []
  const d = createChunkedDownload({ ports: f.ports, sha256: hashBlob, save: (name, bytes) => void files.push({ name, bytes }) })
  const saved = async () => Promise.all(files.map(async (x) => ({ name: x.name, text: await x.bytes.text() })))
  return { f, d, asked, saved, setChunk: (fn: typeof chunk) => { chunk = fn } }
}

it('fetches every chunk in order, checks each, and saves the file whole', async () => {
  const g = gateway('abcdefghij')
  await g.d.start('/srv/data.bin')
  expect(g.asked).toEqual([0, 1, 2])
  expect(await g.saved()).toEqual([{ name: 'data.bin', text: 'abcdefghij' }])
  expect(g.d.get()).toMatchObject({ phase: 'done', name: 'data.bin', partial: false, total: 10 })
  expect(g.f.requests[1]!.path).toBe('/api/files/download/chunk?path=%2Fsrv%2Fdata.bin&index=0&size=10&mtime=1700000000')
})

it('shows how far it has got while it runs', async () => {
  const g = gateway('abcdefghij')
  const seen: number[] = []
  g.d.subscribe(() => { const s = g.d.get(); if (s.phase === 'running') seen.push(s.done) })
  await g.d.start('/srv/data.bin')
  expect(seen).toContain(4)
  expect(seen).toContain(8)
})

it('a chunk whose bytes do not match their check is fetched again, and used when the second matches', async () => {
  const g = gateway('abcdefghij')
  let bad = 1
  g.setChunk((i) => {
    const text = 'abcdefghij'.slice(i * 4, i * 4 + 4)
    if (i === 1 && bad-- > 0) return { status: 200, text: 'XXXX', sha: sha(text) }
    return { status: 200, text, sha: sha(text) }
  })
  await g.d.start('/srv/data.bin')
  expect(g.asked).toEqual([0, 1, 1, 2])
  expect(await g.saved()).toEqual([{ name: 'data.bin', text: 'abcdefghij' }])
})

it('a chunk that fails its check twice stops the download and saves nothing; trying again resumes there', async () => {
  const g = gateway('abcdefghij')
  let broken = true
  g.setChunk((i) => {
    const text = 'abcdefghij'.slice(i * 4, i * 4 + 4)
    return { status: 200, text: i === 1 && broken ? 'XXXX' : text, sha: sha(text) }
  })
  await g.d.start('/srv/data.bin')
  expect(await g.saved()).toEqual([])
  expect(g.d.get()).toMatchObject({ phase: 'failed', done: 4, total: 10, canResume: true })
  broken = false
  g.asked.length = 0
  await g.d.resume()
  expect(g.asked).toEqual([1, 2])
  expect(await g.saved()).toEqual([{ name: 'data.bin', text: 'abcdefghij' }])
})

it('a chunk without a check is treated as one that failed it', async () => {
  const g = gateway('abcd')
  g.setChunk(() => ({ status: 200, text: 'abcd', sha: null }))
  await g.d.start('/srv/data.bin')
  expect(g.d.get()).toMatchObject({ phase: 'failed' })
  expect(await g.saved()).toEqual([])
})

it('a dropped connection stops the download; trying again fetches only the chunks still missing', async () => {
  const g = gateway('abcdefghij')
  let down = true
  g.setChunk((i) => {
    const text = 'abcdefghij'.slice(i * 4, i * 4 + 4)
    return i === 2 && down ? { status: 0, text: '' } : { status: 200, text }
  })
  await g.d.start('/srv/data.bin')
  expect(g.d.get()).toMatchObject({ phase: 'failed', done: 8, canResume: true })
  down = false
  g.asked.length = 0
  await g.d.resume()
  expect(g.asked).toEqual([2])
  expect(await g.saved()).toEqual([{ name: 'data.bin', text: 'abcdefghij' }])
})

it('a file that changes while it downloads starts over once, then gives up', async () => {
  const g = gateway('abcdefghij')
  let changes = 1
  g.setChunk((i) => {
    const text = 'abcdefghij'.slice(i * 4, i * 4 + 4)
    if (i === 1 && changes-- > 0) return { status: 409, text: '' }
    return { status: 200, text }
  })
  await g.d.start('/srv/data.bin')
  expect(g.asked).toEqual([0, 1, 0, 1, 2])
  expect(await g.saved()).toHaveLength(1)

  const h = gateway('abcdefghij')
  h.setChunk(() => ({ status: 409, text: '' }))
  await h.d.start('/srv/data.bin')
  expect(h.d.get()).toMatchObject({ phase: 'failed', canResume: false, message: expect.stringContaining('changing') })
})

it('cancel stops before the next chunk and saves nothing', async () => {
  const g = gateway('abcdefghij')
  g.d.subscribe(() => { const s = g.d.get(); if (s.phase === 'running' && s.done === 4) g.d.cancel() })
  await g.d.start('/srv/data.bin')
  expect(g.d.get()).toMatchObject({ phase: 'cancelled' })
  expect(await g.saved()).toEqual([])
  expect(g.asked.length).toBeLessThan(3)
})

it('a file over the limit asks first; all of it, or only its start saved as .partial', async () => {
  const content = 'abcdefghijklmnop'
  const g = gateway(content, 4)
  const d = createChunkedDownload({ ports: g.f.ports, sha256: hashBlob, save: () => undefined, threshold: 8 })
  await d.start('/srv/data.bin')
  expect(d.get()).toMatchObject({ phase: 'confirm', name: 'data.bin', size: 16, limit: 8 })
  expect(g.asked).toEqual([])
  d.cancel()
  expect(d.get()).toEqual({ phase: 'idle' })

  const saved: string[] = []
  const e = createChunkedDownload({ ports: g.f.ports, sha256: hashBlob, save: (n) => void saved.push(n), threshold: 8 })
  await e.start('/srv/data.bin')
  await e.confirm('start')
  expect(g.asked).toEqual([0, 1])
  expect(saved).toEqual(['data.bin.8 B-of-16 B.partial'])
  expect(e.get()).toMatchObject({ phase: 'done', partial: true, total: 8 })
})

it('a manifest the gateway refuses is a failure that names the reason', async () => {
  const g = gateway('abcd')
  g.f.answerHttp(() => ({ status: 403, body: { error: 'blocked_path' } }))
  await g.d.start('/srv/data.bin')
  expect(g.d.get()).toMatchObject({ phase: 'failed', canResume: false, message: "Seal doesn't show this location." })
})

it('a download stopped because the execution machine did not answer can be resumed', async () => {
  // 502 says the machine was unreachable, not that the file is off limits:
  // the chunks already held are still good, so trying again carries on.
  const g = gateway('abcdefghij')
  let broken = true
  g.setChunk((i) => {
    if (i >= 1 && broken) return { status: 502, text: '' }
    return { status: 200, text: 'abcdefghij'.slice(i * 4, i * 4 + 4) }
  })
  await g.d.start('/srv/data.bin')
  expect(g.d.get()).toMatchObject({ phase: 'failed', done: 4, canResume: true, message: "Seal couldn't reach the execution machine." })
  broken = false
  await g.d.resume()
  expect(await g.saved()).toEqual([{ name: 'data.bin', text: 'abcdefghij' }])
})

it('the confirm limit is 256 MiB, and only a larger file needs it', () => {
  expect(DOWNLOAD_CONFIRM_BYTES).toBe(256 * 1024 * 1024)
  expect(needsConfirm(DOWNLOAD_CONFIRM_BYTES)).toBe(false)
  expect(needsConfirm(DOWNLOAD_CONFIRM_BYTES + 1)).toBe(true)
  expect(needsConfirm(10, 5)).toBe(true)
})

it('says how a download is going in words', () => {
  const base = { path: '/srv/data.bin', name: 'data.bin' }
  expect(describeDownload({ phase: 'idle' })).toBe('')
  expect(describeDownload({ ...base, phase: 'preparing' })).toBe('Getting data.bin ready to download…')
  expect(describeDownload({ ...base, phase: 'running', done: 12_000_000, total: 30_000_000, bytesPerSecond: 1_500_000, secondsLeft: 12 })).toBe('Downloading data.bin: 40 % · 11.4 MB of 28.6 MB · 1.4 MB/s · 12 s left')
  expect(describeDownload({ ...base, phase: 'running', done: 0, total: 30_000_000, bytesPerSecond: null, secondsLeft: null })).toBe('Downloading data.bin: 0 % · 0 B of 28.6 MB')
  expect(describeDownload({ ...base, phase: 'running', done: 1, total: 2, bytesPerSecond: 1, secondsLeft: 150 })).toContain('3 min left')
  expect(describeDownload({ ...base, phase: 'done', savedAs: 'data.bin', partial: false, total: 30 })).toBe('Downloaded data.bin.')
  expect(describeDownload({ ...base, phase: 'done', savedAs: 'data.bin.256.0 MB-of-3.0 GB.partial', partial: true, total: 268_435_456 })).toBe('Saved the first 256.0 MB as data.bin.256.0 MB-of-3.0 GB.partial.')
  expect(describeDownload({ ...base, phase: 'failed', done: 4, total: 10, message: 'Couldn\'t reach Seal.', canResume: true })).toBe("Download of data.bin stopped at 40 %: Couldn't reach Seal.")
  expect(describeDownload({ ...base, phase: 'failed', done: 0, total: 0, message: 'No.', canResume: false })).toBe("Couldn't download data.bin: No.")
  expect(describeDownload({ ...base, phase: 'cancelled' })).toBe('Download of data.bin cancelled.')
})

it('tells a screen reader only when a download starts, passes each quarter, and ends', () => {
  const base = { path: '/srv/data.bin', name: 'data.bin' }
  const at = (done: number) => announceDownload({ ...base, phase: 'running', done, total: 100, bytesPerSecond: null, secondsLeft: null })
  expect(announceDownload({ phase: 'idle' })).toBe('')
  expect([0, 10, 24, 25, 49, 50, 74, 75, 99].map(at)).toEqual([
    'Download started', 'Download started', 'Download started', '25 % complete', '25 % complete', '50 % complete', '50 % complete', '75 % complete', '75 % complete',
  ])
  expect(announceDownload({ ...base, phase: 'done', savedAs: 'data.bin', partial: false, total: 30 })).toBe('Downloaded data.bin.')
  expect(announceDownload({ ...base, phase: 'cancelled' })).toBe('Download of data.bin cancelled.')
})
