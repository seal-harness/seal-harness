import type { Result } from '../api/client'
import { createStart, onMachine, type StartApi } from './start'

type Pending<T> = { resolve(r: Result<T>): void }

function fakeApi() {
  const creates: { choice: unknown; done: Pending<{ session_id: string }> }[] = []
  const sends: { id: string; text: string; done: Pending<unknown> }[] = []
  const api: StartApi = {
    create: (choice) => new Promise((resolve) => creates.push({ choice, done: { resolve } })),
    send: (id, text) => new Promise((resolve) => sends.push({ id, text, done: { resolve } })),
  }
  return { api, creates, sends }
}

const flush = () => new Promise((r) => setTimeout(r))
const lost = { ok: false, error: { kind: 'unknown', message: 'No answer in time.' } } as const

it('creates the session, then sends the first message as a queued message, and ends started', async () => {
  const { api, creates, sends } = fakeApi()
  const start = createStart(api)
  const done = start.start('Add a test', { agent: 'coder' })
  expect(start.get()).toEqual({ phase: 'creating' })
  expect(creates.map((c) => c.choice)).toEqual([{ agent: 'coder' }])
  creates[0]!.done.resolve({ ok: true, value: { session_id: 's9' } })
  await flush()
  expect(start.get()).toEqual({ phase: 'sending', sessionId: 's9' })
  expect(sends.map((s) => [s.id, s.text])).toEqual([['s9', 'Add a test']])
  sends[0]!.done.resolve({ ok: true, value: { kind: 'queued' } })
  expect(await done).toEqual({ phase: 'started', sessionId: 's9' })
})

it('a second start while the first is running creates nothing more', async () => {
  const { api, creates, sends } = fakeApi()
  const start = createStart(api)
  void start.start('Once', {})
  void start.start('Once', {})
  creates[0]!.done.resolve({ ok: true, value: { session_id: 's1' } })
  await flush()
  void start.start('Once', {})
  sends[0]!.done.resolve({ ok: true, value: null })
  await flush()
  void start.start('Once', {})
  expect(creates).toHaveLength(1)
  expect(sends).toHaveLength(1)
})

it('a create with no answer is unsure, and only an explicit "anyway" creates again', async () => {
  const { api, creates } = fakeApi()
  const start = createStart(api)
  const first = start.start('Lost', {})
  creates[0]!.done.resolve(lost)
  expect((await first).phase).toBe('unsure')
  await start.start('Lost', {})
  expect(creates).toHaveLength(1)
  void start.start('Lost', {}, { anyway: true })
  expect(creates).toHaveLength(2)
})

it('a damaged answer to create counts as unsure, a refusal as not created', async () => {
  const { api, creates } = fakeApi()
  const start = createStart(api)
  const first = start.start('x', {})
  creates[0]!.done.resolve({ ok: false, error: { kind: 'failed', message: "Seal's answer couldn't be read." } })
  expect((await first).phase).toBe('unsure')
  const other = createStart(api)
  const second = other.start('x', {})
  creates[1]!.done.resolve({ ok: false, error: { kind: 'refused', status: 400, message: 'bad agent' } })
  expect(await second).toMatchObject({ phase: 'refused', error: { message: 'bad agent' } })
  void other.start('x', {})
  expect(creates).toHaveLength(3)
})

it('a session created but its message refused is shown as half done; sending again uses the same session', async () => {
  const { api, creates, sends } = fakeApi()
  const start = createStart(api)
  const first = start.start('Hello', {})
  creates[0]!.done.resolve({ ok: true, value: { session_id: 's2' } })
  await flush()
  sends[0]!.done.resolve({ ok: false, error: { kind: 'refused', status: 409, message: 'busy' } })
  expect(await first).toMatchObject({ phase: 'not-sent', sessionId: 's2', error: { message: 'busy' } })
  await start.start('Hello', {})
  expect(creates).toHaveLength(1)
  const again = start.sendAgain('Hello')
  expect(sends.map((s) => s.id)).toEqual(['s2', 's2'])
  sends[1]!.done.resolve({ ok: true, value: null })
  expect(await again).toEqual({ phase: 'started', sessionId: 's2' })
})

it('a first message with no answer is unsure and is never sent again by itself', async () => {
  const { api, creates, sends } = fakeApi()
  const start = createStart(api)
  const first = start.start('Hello', {})
  creates[0]!.done.resolve({ ok: true, value: { session_id: 's3' } })
  await flush()
  sends[0]!.done.resolve(lost)
  expect(await first).toEqual({ phase: 'send-unsure', sessionId: 's3' })
  await start.sendAgain('Hello')
  await start.start('Hello', {})
  expect(sends).toHaveLength(1)
  expect(creates).toHaveLength(1)
})

it('sets the session up between create and the first message', async () => {
  const { api, creates, sends } = fakeApi()
  const start = createStart(api)
  const prepares: Pending<unknown>[] = []
  const ids: string[] = []
  const done = start.start('Fix it', {}, { prepare: (id) => new Promise((resolve) => { ids.push(id); prepares.push({ resolve }) }) })
  creates[0]!.done.resolve({ ok: true, value: { session_id: 's4' } })
  await flush()
  expect(start.get()).toEqual({ phase: 'preparing', sessionId: 's4' })
  expect(ids).toEqual(['s4'])
  expect(sends).toHaveLength(0)
  prepares[0]!.resolve({ ok: true, value: null })
  await flush()
  expect(sends.map((s) => [s.id, s.text])).toEqual([['s4', 'Fix it']])
  sends[0]!.done.resolve({ ok: true, value: null })
  expect(await done).toEqual({ phase: 'started', sessionId: 's4' })
})

it('a failed setup keeps the message unsent; Send anyway sends it to the same session, and nothing makes another', async () => {
  const { api, creates, sends } = fakeApi()
  const start = createStart(api)
  const failed = { ok: false, error: { kind: 'refused', status: 400, message: "Seal couldn't set up git://h/r: clone failed" } } as const
  const first = start.start('Fix it', {}, { prepare: async () => failed })
  creates[0]!.done.resolve({ ok: true, value: { session_id: 's5' } })
  expect(await first).toEqual({ phase: 'not-prepared', sessionId: 's5', error: failed.error })
  expect(sends).toHaveLength(0)
  await start.start('Fix it', {}, { prepare: async () => failed })
  await start.start('Fix it', {}, { anyway: true })
  start.reset()
  expect(creates).toHaveLength(1)
  expect(start.get().phase).toBe('not-prepared')
  const anyway = start.sendAnyway('Fix it')
  expect(sends.map((s) => s.id)).toEqual(['s5'])
  sends[0]!.done.resolve({ ok: true, value: null })
  expect(await anyway).toEqual({ phase: 'started', sessionId: 's5' })
})

it('sends the chosen machine with the create, and no machine when none was chosen', async () => {
  const { api, creates } = fakeApi()
  void createStart(api).start('On the builder', onMachine({ agent: 'coder' }, 'builder'))
  void createStart(api).start('Anywhere', onMachine({ agent: 'coder' }, null))
  expect(creates.map((c) => c.choice)).toEqual([{ agent: 'coder', machine: 'builder' }, { agent: 'coder' }])
  expect(Object.keys(creates[1]!.choice as object)).not.toContain('machine')
})
