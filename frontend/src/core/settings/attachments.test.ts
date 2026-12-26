import type { HttpRequest } from '../ports'
import { createFakePorts } from '../connection/fakePorts'
import { attachmentLimits } from '../attachments/limits'
import { createAttachmentsPage, limitsBody, limitsProblem, type LimitsForm } from './attachments'

const tick = () => new Promise((r) => setTimeout(r))

const body = (maxFileMb = 20) => ({
  maxUnsentMbPerSession: 200, maxFileMb, maxFilesPerMessage: 10,
  defaults: { maxUnsentMbPerSession: 200, maxFileMb: 20, maxFilesPerMessage: 10 },
  bounds: { maxUnsentMbPerSession: { min: 1, max: 4096 }, maxFileMb: { min: 1, max: 512 }, maxFilesPerMessage: { min: 1, max: 100 } },
})
const bounds = body().bounds
const form = (f: Partial<LimitsForm> = {}): LimitsForm => ({ maxFileMb: '20', maxFilesPerMessage: '10', maxUnsentMbPerSession: '200', ...f })

function gateway(answer: (req: HttpRequest) => { status: number; body: unknown }) {
  const fake = createFakePorts()
  fake.ports.http = (req) => { fake.requests.push(req); return Promise.resolve(answer(req)) }
  return fake
}

it('a limit must be a whole number in its range; the sentence names the range', () => {
  expect(limitsProblem(form(), bounds)).toBeNull()
  expect(limitsProblem(form({ maxFileMb: null }), bounds)).toBeNull()
  expect(limitsProblem(form({ maxFileMb: '2.5' }), bounds)).toBe('The largest file is a whole number of MB from 1 to 512.')
  expect(limitsProblem(form({ maxFilesPerMessage: '0' }), bounds)).toBe('The most files in one message is a whole number from 1 to 100.')
  expect(limitsProblem(form({ maxUnsentMbPerSession: '' }), bounds)).toBe('The most unsent files in a session is a whole number of MB from 1 to 4096.')
})

it('sends only the limits that changed; a reset sends null', () => {
  const stored = { maxFileMb: 20, maxFilesPerMessage: 10, maxUnsentMbPerSession: 200 }
  expect(limitsBody(form({ maxFileMb: '5' }), stored)).toEqual({ maxFileMb: 5 })
  expect(limitsBody(form({ maxFilesPerMessage: null }), stored)).toEqual({ maxFilesPerMessage: null })
})

it('opening only reads; a saved change is kept in the tab until saved, then shared with message boxes', async () => {
  let stored = body()
  const fake = gateway((req) => {
    if (req.method === 'PUT') { stored = body((req.body as { maxFileMb: number }).maxFileMb); return { status: 200, body: stored } }
    return { status: 200, body: stored }
  })
  const page = createAttachmentsPage(fake.ports)
  await tick()
  expect(fake.requests.map((r) => r.method)).toEqual(['GET'])
  page.edit({ ...page.form()!, maxFileMb: '5' })
  expect(createAttachmentsPage(fake.ports).drafts.get().items.form).toMatchObject({ maxFileMb: '5' })
  const r = await page.save()
  expect(r.ok).toBe(true)
  expect(fake.requests[fake.requests.length - 1]).toMatchObject({ method: 'PUT', body: { maxFileMb: 5 } })
  expect(page.drafts.get().items).toEqual({})
  expect(attachmentLimits(fake.ports).limits()?.maxFileMb).toBe(5)
})

it('a refused save says so in a fixed sentence, never the gateway text', async () => {
  const fake = gateway((req) => (req.method === 'PUT'
    ? { status: 400, body: { error: 'maxFileMb must be <script>', code: 'bad_request' } }
    : { status: 200, body: body() }))
  const page = createAttachmentsPage(fake.ports)
  await tick()
  page.edit({ ...page.form()!, maxFileMb: '5' })
  const r = await page.save()
  expect(r).toMatchObject({ ok: false, error: { kind: 'refused', message: 'Seal refused these limits. Each must be a whole number within its range.' } })
  expect(page.drafts.get().items.form).toMatchObject({ maxFileMb: '5' })
})

it('limits changed elsewhere while edited keep the draft and wait for a choice', async () => {
  let stored = body()
  const fake = gateway(() => ({ status: 200, body: stored }))
  const page = createAttachmentsPage(fake.ports)
  await tick()
  page.edit({ ...page.form()!, maxFileMb: '5' })
  stored = body(7)
  page.state.refresh()
  await tick()
  expect(page.drift()).toBe('changed')
  expect((await page.save()).ok).toBe(false)
  expect(fake.requests.filter((r) => r.method === 'PUT')).toEqual([])
  page.keepMine()
  expect(page.drift()).toBe('none')
})
