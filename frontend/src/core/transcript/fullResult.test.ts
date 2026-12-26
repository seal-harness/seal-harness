import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest } from '../ports'
import { appendText, createFullPart, createOutputPart } from './fullResult'
import { parseReferenceLine } from './outputLog'
import { PART_BYTES } from './load'

const settle = () => new Promise((r) => setTimeout(r, 0))
const flush = async () => {
  for (let i = 0; i < 20; i++) await settle()
}

const query = (req: HttpRequest) => new URL(req.path, 'http://gw').searchParams

/** A gateway holding one ASCII result, answering slices of it as the route does. */
function gatewayWith(full: string) {
  const fake = createFakePorts()
  fake.answerHttp((req) => {
    const q = query(req)
    const offset = Number(q.get('offset'))
    const end = Math.min(full.length, offset + Number(q.get('limit')))
    return { status: 200, body: { text: full.slice(offset, end), offset, nextOffset: end >= full.length ? null : end, totalBytes: full.length } }
  })
  return fake
}

const ref = { entryId: '57', block: 0, part: 0 }
const shortened = (full: string, preview = 16) => ({ text: full.slice(0, preview), more: { ref, totalBytes: full.length } })

function opened(fake: ReturnType<typeof createFakePorts>, full: string) {
  const part = createFullPart(fake.ports, 's1', shortened(full))
  part.open()
  return part
}

it('loads the rest in parts of at most the part size, in order, until there is nothing after', async () => {
  const full = 'x'.repeat(PART_BYTES * 2 + 100)
  const fake = gatewayWith(full)
  const part = opened(fake, full)
  await flush()
  expect(part.get().state).toBe('done')
  expect(part.get().pieces.join('')).toBe(full)
  expect(part.get().loaded).toBe(full.length)
  const asked = fake.requests.map(query)
  expect(asked.map((q) => [q.get('entry'), q.get('block'), q.get('part'), Number(q.get('offset'))])).toEqual([
    ['57', '0', '0', 16], ['57', '0', '0', 16 + PART_BYTES], ['57', '0', '0', 16 + 2 * PART_BYTES],
  ])
  expect(asked.every((q) => Number(q.get('limit')) <= PART_BYTES)).toBe(true)
  expect(fake.requests[0]!.path.startsWith('/api/sessions/s1/transcript/tool-result?')).toBe(true)
})

it('closed, lets go of all but the preview, also of a part that arrives later', async () => {
  const full = 'y'.repeat(PART_BYTES + 1000)
  const fake = gatewayWith(full)
  const part = opened(fake, full)
  await settle()
  part.close()
  await flush()
  expect(part.get()).toMatchObject({ loaded: 16, state: 'closed' })
  expect(part.get().pieces.join('')).toBe(full.slice(0, 16))
  expect(fake.requests.length).toBeLessThanOrEqual(2)
  // Opened again, it loads again from the preview.
  part.open()
  await flush()
  expect(part.get().pieces.join('')).toBe(full)
})

it('opened twice, asks for each part once', async () => {
  const full = 'v'.repeat(1000)
  const fake = gatewayWith(full)
  const part = opened(fake, full)
  part.open()
  await flush()
  expect(fake.requests).toHaveLength(1)
  expect(part.get().pieces.join('')).toBe(full)
})

it('never appends an answer that starts somewhere else', async () => {
  const fake = createFakePorts()
  fake.answerHttp(() => ({ status: 200, body: { text: 'from elsewhere', offset: 500, nextOffset: null, totalBytes: 1000 } }))
  const part = opened(fake, 'z'.repeat(1000))
  await flush()
  expect(part.get().state).toBe('failed')
  expect(part.get().pieces.join('')).toBe('z'.repeat(16))
})

it('after a part fails, carries on from the same place once asked to', async () => {
  const full = 'w'.repeat(300)
  const fake = gatewayWith(full)
  const answer = (req: HttpRequest) => {
    const q = query(req)
    const offset = Number(q.get('offset'))
    return { status: 200, body: { text: full.slice(offset), offset, nextOffset: null, totalBytes: full.length } }
  }
  fake.answerHttp(() => ({ status: 500, body: { error: 'no' } }))
  const part = opened(fake, full)
  await flush()
  expect(part.get().state).toBe('failed')
  fake.answerHttp(answer)
  part.retry()
  part.retry()
  await flush()
  expect(part.get().pieces.join('')).toBe(full)
  expect(fake.requests.map((r) => query(r).get('offset'))).toEqual(['16', '16'])
})

it('holds the text as whole lines and the line still coming in, so a new part only adds lines', () => {
  const first = appendText([], 'one\ntw')
  expect(first).toEqual(['one\n', 'tw'])
  const second = appendText(first, 'o\nthree\nfo')
  expect(second).toEqual(['one\n', 'two\nthree\n', 'fo'])
  expect(second[0]).toBe(first[0])
  expect(appendText(second, 'ur')).toEqual(['one\n', 'two\nthree\n', 'four'])
})


it('parses a tool-output reference line and keeps the body', () => {
  expect(parseReferenceLine('[output \u2192 000007.log, 212 bytes]\nhello')).toEqual({ file: '000007.log', bytes: 212, body: 'hello' })
  expect(parseReferenceLine('[output \u2192 000007.log, 0 bytes]')).toEqual({ file: '000007.log', bytes: 0, body: '' })
  expect(parseReferenceLine('not a reference')).toBeNull()
})

it('loads a tool-output log through the tool-output route from byte zero', async () => {
  const full = 'z'.repeat(PART_BYTES + 100)
  const fake = gatewayWith(full)
  const part = createOutputPart(fake.ports, 's1', '000007.log', full.length)
  part.open()
  await flush()
  expect(part.get().state).toBe('done')
  expect(part.get().pieces.join('')).toBe(full)
  const q = fake.requests.map(query)
  expect(q.map((x) => [x.get('file'), Number(x.get('offset'))])).toEqual([
    ['000007.log', 0], ['000007.log', PART_BYTES],
  ])
  expect(fake.requests[0]!.path.startsWith('/api/sessions/s1/tool-output?')).toBe(true)
})
