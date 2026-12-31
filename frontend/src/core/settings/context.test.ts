import type { HttpRequest } from '../ports'
import { createFakePorts } from '../connection/fakePorts'
import { createContextPage, formOf, thresholdProblem, type ThresholdForm } from './context'

const tick = () => new Promise((r) => setTimeout(r))

const body = (warnAtPercent = 80) => ({
  warnAtPercent,
  defaults: { warnAtPercent: 80 },
  bounds: { warnAtPercent: { min: 1, max: 100 } },
})
const bounds = body().bounds
const form = (warnAtPercent: string | null = '80'): ThresholdForm => ({ warnAtPercent })

function gateway(answer: (req: HttpRequest) => { status: number; body: unknown }) {
  const fake = createFakePorts()
  fake.ports.http = (req) => { fake.requests.push(req); return Promise.resolve(answer(req)) }
  return fake
}

it('the threshold must be a whole number of percent in its range; the sentence names the range', () => {
  expect(thresholdProblem(form(), bounds)).toBeNull()
  expect(thresholdProblem(form(null), bounds)).toBeNull()
  for (const bad of ['0', '101', 'abc', '60.5', '']) {
    expect(thresholdProblem(form(bad), bounds)).toBe('Warn at is a whole number of percent from 1 to 100.')
  }
})

it('the form starts from the value in effect', () => {
  expect(formOf(body(60))).toEqual({ warnAtPercent: '60' })
  expect(formOf(body(80))).toEqual({ warnAtPercent: '80' })
})

it('opening only reads; an edit is kept in the tab; a save sends the number and shows the saved value', async () => {
  let stored = body()
  const fake = gateway((req) => {
    if (req.method === 'PUT') {
      stored = body((req.body as { warnAtPercent: number }).warnAtPercent)
      return { status: 200, body: stored }
    }
    return { status: 200, body: stored }
  })
  const page = createContextPage(fake.ports)
  await tick()
  expect(fake.requests.map((r) => r.method)).toEqual(['GET'])

  page.edit({ warnAtPercent: '60' })
  expect(page.form()).toEqual({ warnAtPercent: '60' })
  expect(page.drift()).toBe('none')

  const r = await page.save()
  expect(r.ok).toBe(true)
  const put = fake.requests.find((q) => q.method === 'PUT')
  expect(put?.body).toEqual({ warnAtPercent: 60 })
  expect(page.form()).toEqual({ warnAtPercent: '60' })
  expect(page.drift()).toBe('none')
})

it('Reset sends null and the field shows the default again', async () => {
  let stored = body(60)
  const fake = gateway((req) => {
    if (req.method === 'PUT') {
      const w = (req.body as { warnAtPercent: number | null }).warnAtPercent
      stored = body(w === null ? 80 : w)
      return { status: 200, body: stored }
    }
    return { status: 200, body: stored }
  })
  const page = createContextPage(fake.ports)
  await tick()
  page.edit({ warnAtPercent: null })
  const r = await page.save()
  expect(r.ok).toBe(true)
  expect(fake.requests.find((q) => q.method === 'PUT')?.body).toEqual({ warnAtPercent: null })
  expect(page.form()).toEqual({ warnAtPercent: '80' })
})

it('a value outside the range is refused before any request is sent', async () => {
  const fake = gateway(() => ({ status: 200, body: body() }))
  const page = createContextPage(fake.ports)
  await tick()
  page.edit({ warnAtPercent: '101' })
  const r = await page.save()
  expect(r.ok).toBe(false)
  expect(fake.requests.map((q) => q.method)).toEqual(['GET'])
})

it('an edit changed elsewhere asks which version to go on with', async () => {
  let stored = body()
  const fake = gateway(() => ({ status: 200, body: stored }))
  const page = createContextPage(fake.ports)
  await tick()
  page.edit({ warnAtPercent: '60' })
  stored = body(70)
  page.state.reload()
  await tick()
  expect(page.drift()).toBe('changed')
})

it('an unreadable settings file says so rather than blaming the threshold', async () => {
  let stored = body()
  const fake = gateway((req) => {
    if (req.method === 'PUT') {
      return { status: 503, body: { error: 'no', code: 'settings_unreadable' } }
    }
    return { status: 200, body: stored }
  })
  const page = createContextPage(fake.ports)
  await tick()
  page.edit({ warnAtPercent: '60' })
  stored = body()
  const r = await page.save()
  expect(r.ok).toBe(false)
  if (!r.ok) expect(r.error.message).toBe("Seal can't read its settings file, so nothing was changed.")
})
