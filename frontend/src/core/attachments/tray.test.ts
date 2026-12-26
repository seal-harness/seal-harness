import type { Attachment, LocalFile } from '../api/attachments'
import { uploadAttachment } from '../api/attachments'
import type { Result } from '../api/client'
import { createFakePorts } from '../connection/fakePorts'
import { isCommand } from '../drafts/drafts'
import { createTray, guessKind, MAX_FILE_BYTES, sendRefusalText, uploadOutcome, type TrayDeps } from './tray'

const flush = () => new Promise((r) => setTimeout(r))

const file = (name: string, size = 10, type = 'text/plain'): LocalFile => ({ name, size, type, bytes: new Blob(['x']) })
const stored = (id: string, name: string): Attachment => ({ attachmentId: id, name, size: 10, kind: 'file', mediaType: 'text/plain', path: `uploads/${name}` })

type Call = { sessionId: string; name: string; uploadId: string; answer(r: Result<Attachment>): void; progress(sent: number, total: number): void }

function fakeDeps() {
  const calls: Call[] = []
  let n = 0
  const deps: TrayDeps = {
    upload: (sessionId, f, uploadId, onProgress) =>
      new Promise((resolve) => calls.push({ sessionId, name: f.name, uploadId, answer: resolve, progress: onProgress })),
    newId: () => `u${++n}`,
  }
  return { deps, calls }
}

const lost = { ok: false, error: { kind: 'unknown', message: 'No answer in time.' } } as const

describe('limits checked in the browser', () => {
  it('refuses a file over 20 MB before any upload, and says why', () => {
    const { deps, calls } = fakeDeps()
    const tray = createTray(deps, 's1')
    tray.add([file('big.bin', MAX_FILE_BYTES + 1), file('ok.txt')])
    expect(tray.get().chips.map((c) => c.name)).toEqual(['ok.txt'])
    expect(tray.get().refused).toEqual(['big.bin is larger than 20 MB, so it was not added.'])
    expect(calls.map((c) => c.name)).toEqual(['ok.txt'])
  })

  it('takes at most 10 files for one message', () => {
    const { deps } = fakeDeps()
    const tray = createTray(deps)
    tray.add(Array.from({ length: 9 }, (_, i) => file(`f${i}.txt`)))
    tray.add([file('ten.txt'), file('eleven.txt'), file('twelve.txt')])
    expect(tray.get().chips).toHaveLength(10)
    expect(tray.get().refused).toEqual(['A message can carry at most 10 files, so eleven.txt and twelve.txt were not added.'])
    tray.dismiss()
    expect(tray.get().refused).toEqual([])
  })

  it('guesses an image only for the kinds and sizes a model takes', () => {
    expect(guessKind({ type: 'image/png', size: 100 })).toBe('image')
    expect(guessKind({ type: 'image/png', size: 6_000_000 })).toBe('file')
    expect(guessKind({ type: 'image/svg+xml', size: 100 })).toBe('file')
  })
})

describe('uploads', () => {
  it('gives every file its own upload id and shows its progress', async () => {
    const { deps, calls } = fakeDeps()
    const tray = createTray(deps, 's1')
    tray.add([file('a.txt'), file('b.txt')])
    expect(calls.map((c) => [c.sessionId, c.name, c.uploadId])).toEqual([['s1', 'a.txt', 'u1'], ['s1', 'b.txt', 'u2']])
    calls[0]!.progress(5, 10)
    expect(tray.get().chips[0]!.state).toEqual({ s: 'uploading', sent: 5, total: 10 })
    calls[0]!.answer({ ok: true, value: stored('att_a', 'a.txt') })
    await flush()
    expect(tray.get().chips[0]!.state).toEqual({ s: 'done', attachment: stored('att_a', 'a.txt') })
  })

  it('runs at most three uploads at once', async () => {
    const { deps, calls } = fakeDeps()
    const tray = createTray(deps, 's1')
    tray.add([file('1'), file('2'), file('3'), file('4')])
    expect(calls).toHaveLength(3)
    expect(tray.get().chips[3]!.state).toEqual({ s: 'queued' })
    calls[0]!.answer({ ok: true, value: stored('att_1', '1') })
    await flush()
    expect(calls.map((c) => c.name)).toEqual(['1', '2', '3', '4'])
  })

  it('retries an unconfirmed upload with the same upload id', async () => {
    const { deps, calls } = fakeDeps()
    const tray = createTray(deps, 's1')
    tray.add([file('a.txt')])
    calls[0]!.answer(lost)
    await flush()
    const chip = tray.get().chips[0]!
    expect(chip.state.s).toBe('unsure')
    tray.retry(chip.key)
    expect(calls.map((c) => c.uploadId)).toEqual(['u1', 'u1'])
  })

  it('reaches the gateway with the upload id, name and type, through the request client', async () => {
    const fake = createFakePorts()
    fake.answerUploads(() => ({ status: 200, body: stored('att_a', 'a b.txt') }))
    const tray = createTray({ upload: (sid, f, id, p) => uploadAttachment(fake.ports, sid, f, id, p), newId: fake.ports.ids.next }, 's/1')
    tray.add([file('a b.txt')])
    await flush()
    await flush()
    expect(fake.uploads.map((u) => [u.path, u.contentType])).toEqual([
      ['/api/sessions/s%2F1/attachments?name=a%20b.txt&uploadId=id-1', 'text/plain'],
    ])
    expect(tray.ids()).toEqual(['att_a'])
  })

  it('waits for a session on the new-session page, then uploads every file', async () => {
    const { deps, calls } = fakeDeps()
    const tray = createTray(deps)
    tray.add([file('a.txt')])
    expect(calls).toHaveLength(0)
    expect(tray.block('', isCommand)).toBe('uploading')
    const done = tray.uploadTo('s7')
    expect(calls.map((c) => c.sessionId)).toEqual(['s7'])
    calls[0]!.answer({ ok: true, value: stored('att_a', 'a.txt') })
    expect(await done).toBe(true)
    expect(tray.ids()).toEqual(['att_a'])
  })

  it('reports a failed upload at the end of uploadTo, and tries an unconfirmed one again', async () => {
    const { deps, calls } = fakeDeps()
    const tray = createTray(deps)
    tray.add([file('a.txt'), file('b.txt')])
    const first = tray.uploadTo('s7')
    calls[0]!.answer(lost)
    calls[1]!.answer({ ok: false, error: { kind: 'refused', status: 413, message: 'raw text', reason: 'too-large' } })
    expect(await first).toBe(false)
    expect(tray.get().chips.map((c) => c.state)).toEqual([
      { s: 'unsure', why: "Couldn't confirm the upload. Retry is safe: the file is not stored twice." },
      { s: 'failed', why: 'This file is larger than 20 MB.' },
    ])
    const again = tray.uploadTo('s7')
    expect(calls.map((c) => c.uploadId)).toEqual(['u1', 'u2', 'u1'])
    calls[2]!.answer({ ok: true, value: stored('att_a', 'a.txt') })
    expect(await again).toBe(false) // b.txt still failed: only a person retries or removes it
  })
})

describe('blocking Send', () => {
  it('blocks while uploading, on a failure, on an unconfirmed upload, and with a command', async () => {
    const { deps, calls } = fakeDeps()
    const tray = createTray(deps, 's1')
    expect(tray.block('', isCommand)).toBeNull()
    tray.add([file('a.txt')])
    expect(tray.block('hi', isCommand)).toBe('uploading')
    calls[0]!.answer({ ok: false, error: { kind: 'failed', status: 502, message: 'x', reason: 'store-failed' } })
    await flush()
    expect(tray.block('hi', isCommand)).toBe('failed')
    tray.retry(tray.get().chips[0]!.key)
    calls[1]!.answer(lost)
    await flush()
    expect(tray.block('hi', isCommand)).toBe('unsure')
    tray.retry(tray.get().chips[0]!.key)
    calls[2]!.answer({ ok: true, value: stored('att_a', 'a.txt') })
    await flush()
    expect(tray.block('hi', isCommand)).toBeNull()
    expect(tray.block('/help', isCommand)).toBe('command')
  })

  it('a removed file no longer blocks, and sent files leave the box', async () => {
    const { deps, calls } = fakeDeps()
    const tray = createTray(deps, 's1')
    tray.add([file('a.txt'), file('b.txt')])
    calls[0]!.answer({ ok: true, value: stored('att_a', 'a.txt') })
    calls[1]!.answer({ ok: false, error: { kind: 'refused', status: 400, message: 'x', reason: 'invalid-request' } })
    await flush()
    tray.remove(tray.get().chips[1]!.key)
    expect(tray.block('', isCommand)).toBeNull()
    tray.sent(tray.ids())
    expect(tray.get().chips).toEqual([])
  })
})

describe('reasons become fixed sentences', () => {
  it.each([
    ['invalid-request', 'Seal could not take this file.'],
    ['too-large', 'This file is larger than 20 MB.'],
    ['too-many', 'A message can carry at most 10 files.'],
    ['unknown-attachment', 'Seal no longer has this file. Remove it and add it again.'],
    ['already-sent', 'This file was already sent. Remove it and add it again.'],
    ['store-failed', "Seal couldn't save this file in the session's working copy."],
  ])('%s', (reason, sentence) => {
    expect(uploadOutcome({ kind: 'refused', message: 'the gateway text', reason })).toEqual({ s: 'failed', why: sentence })
  })

  it('never shows the gateway text, even for an unknown reason', () => {
    expect(uploadOutcome({ kind: 'refused', message: '<b>raw</b>', reason: 'new-thing' })).toEqual({ s: 'failed', why: 'Seal refused this file.' })
    expect(uploadOutcome({ kind: 'failed', message: 'trace' })).toEqual({ s: 'failed', why: "Seal couldn't store this file." })
  })

  it('an upload still being stored can be tried again', () => {
    expect(uploadOutcome({ kind: 'refused', status: 409, message: 'x', reason: 'upload-in-progress' }).s).toBe('unsure')
  })

  it('a refused Send names the attachment problem in a fixed sentence', () => {
    expect(sendRefusalText({ kind: 'refused', message: 'raw', reason: 'already-sent' })).toBe('One of the files was already sent. Remove it and add it again.')
    expect(sendRefusalText({ kind: 'refused', message: 'session not found' })).toBe('session not found')
  })
})

describe('limits set in Settings', () => {
  const limits = { maxFileMb: 2, maxFilesPerMessage: 3, maxUnsentMbPerSession: 50 }

  it('checks files against the limits in effect, not the built-in ones', () => {
    const { deps, calls } = fakeDeps()
    let now: typeof limits | null = null
    const tray = createTray({ ...deps, limits: () => now }, 's1')
    tray.add([file('fine.bin', 3 * 1024 * 1024)])
    expect(tray.get().refused).toEqual([])
    now = limits
    tray.add([file('big.bin', 2 * 1024 * 1024 + 1), file('b'), file('c'), file('d')])
    expect(tray.get().refused).toEqual([
      'big.bin is larger than 2 MB, so it was not added.',
      'A message can carry at most 3 files, so d was not added.',
    ])
    expect(calls.map((c) => c.name)).toEqual(['fine.bin', 'b', 'c'])
  })

  it('names the limits in effect when the gateway refuses', () => {
    expect(uploadOutcome({ kind: 'refused', status: 413, message: 'x', reason: 'too-large' }, limits)).toEqual({ s: 'failed', why: 'This file is larger than 2 MB.' })
    expect(uploadOutcome({ kind: 'refused', status: 413, message: 'x', reason: 'session-upload-limit' }, limits))
      .toEqual({ s: 'failed', why: 'This session already holds the most unsent files allowed (50 MB). Send or remove some first.' })
    expect(sendRefusalText({ kind: 'refused', message: 'raw', reason: 'too-many' }, limits)).toBe('A message can carry at most 3 files.')
  })

  it('a refusal for the session limit is a fixed sentence with the built-in limit too', () => {
    expect(uploadOutcome({ kind: 'refused', status: 413, message: 'raw', reason: 'session-upload-limit' }))
      .toEqual({ s: 'failed', why: 'This session already holds the most unsent files allowed (200 MB). Send or remove some first.' })
  })
})

it('files added before the limits are known wait for them, then are checked against them', async () => {
  const { deps, calls } = fakeDeps()
  let now: { maxFileMb: number; maxFilesPerMessage: number; maxUnsentMbPerSession: number } | null = null
  let known!: () => void
  const ready = new Promise<void>((r) => { known = r })
  const tray = createTray({ ...deps, limits: () => now, limitsReady: () => ready }, 's1')
  tray.add([file('big.bin', 2 * 1024 * 1024)])
  expect(tray.get().chips).toEqual([])
  now = { maxFileMb: 1, maxFilesPerMessage: 10, maxUnsentMbPerSession: 200 }
  known()
  await flush()
  expect(tray.get().refused).toEqual(['big.bin is larger than 1 MB, so it was not added.'])
  expect(calls).toEqual([])
})
