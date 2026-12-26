import type { Result } from '../api/client'
import { createEmptySetup, type EmptySetupApi } from './emptySetup'

const good: Result<unknown> = { ok: true, value: null }
const no: Result<unknown> = { ok: false, error: { kind: 'refused', status: 404, message: 'session not found' } }

function fake(answer: Result<unknown> = good) {
  const calls: string[] = []
  let release: () => void = () => {}
  let hold = false
  const reply = (call: string) => {
    calls.push(call)
    if (!hold) return Promise.resolve(answer)
    hold = false
    return new Promise<Result<unknown>>((r) => { release = () => r(answer) })
  }
  const api: EmptySetupApi = {
    setAgent: (a) => reply(`agent ${a}`),
    clearAgent: () => reply('no-agent'),
    setPrompt: (text, name) => reply(`prompt ${name} ${text}`),
    setFrontMatter: (on) => reply(`front-matter ${on}`),
  }
  return { api, calls, holdNext: () => { hold = true }, release: () => release() }
}

it('starts from what the session has', () => {
  const s = createEmptySetup(fake().api, { agent: 'writer', frontMatter: false })
  expect(s.get()).toEqual({ agent: 'writer', file: null, frontMatter: false, busy: false, error: null })
})

it('binds the chosen agent, or none', async () => {
  const f = fake()
  const s = createEmptySetup(f.api, { agent: 'writer', frontMatter: true })
  await s.chooseAgent('reviewer')
  expect(s.get().agent).toBe('reviewer')
  await s.chooseAgent(null)
  expect(s.get().agent).toBeNull()
  expect(f.calls).toEqual(['agent reviewer', 'no-agent'])
})

it('shows a change at once, and takes it back with the reason when Seal refuses it', async () => {
  const f = fake(no)
  f.holdNext()
  const s = createEmptySetup(f.api, { agent: 'writer', frontMatter: true })
  const done = s.setFrontMatter(false)
  expect(s.get()).toMatchObject({ frontMatter: false, busy: true })
  f.release()
  await done
  expect(s.get()).toMatchObject({ frontMatter: true, busy: false, error: "Seal couldn't change this: session not found" })
  await s.chooseAgent('reviewer')
  expect(s.get().agent).toBe('writer')
})

it('a one-off agent file replaces the agent; removing it binds the default agent again', async () => {
  const f = fake()
  const s = createEmptySetup(f.api, { agent: 'writer', frontMatter: true })
  await s.useFile({ name: 'one.md', content: 'You review.' })
  expect(s.get()).toMatchObject({ agent: null, file: { name: 'one.md' } })
  await s.removeFile('writer')
  expect(s.get()).toMatchObject({ agent: 'writer', file: null })
  await s.useFile({ name: 'two.md', content: 'x' })
  await s.removeFile(null)
  expect(f.calls).toEqual(['prompt one.md You review.', 'prompt  ', 'agent writer', 'prompt two.md x', 'prompt  ', 'no-agent'])
  expect(s.get()).toMatchObject({ agent: null, file: null })
})

it('follows the session while nothing was changed here', () => {
  const s = createEmptySetup(fake().api, { agent: 'writer', frontMatter: true })
  s.seen({ agent: 'reviewer', frontMatter: false })
  expect(s.get()).toMatchObject({ agent: 'reviewer', frontMatter: false })
})

it('starts from the agent file the session uses, not from an agent of that name', async () => {
  const f = fake()
  const s = createEmptySetup(f.api, { agent: 'drop.md', agentFile: 'drop.md', frontMatter: true })
  expect(s.get()).toMatchObject({ agent: null, file: { name: 'drop.md' } })
  await s.removeFile('writer')
  expect(s.get()).toMatchObject({ agent: 'writer', file: null })
  expect(f.calls).toEqual(['prompt  ', 'agent writer'])
})

it('follows a session that starts or stops using an agent file elsewhere', () => {
  const s = createEmptySetup(fake().api, { agent: 'writer', frontMatter: true })
  s.seen({ agent: 'drop.md', agentFile: 'drop.md', frontMatter: true })
  expect(s.get()).toMatchObject({ agent: null, file: { name: 'drop.md' } })
  s.seen({ agent: 'writer', agentFile: null, frontMatter: true })
  expect(s.get()).toMatchObject({ agent: 'writer', file: null })
})
