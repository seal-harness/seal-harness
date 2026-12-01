import type { Result } from '../api/client'
import { needsSetup, prepareSession, type SessionSetup, type SetupApi } from './setup'

const good: Result<unknown> = { ok: true, value: null }
const no = (message: string): Result<never> => ({ ok: false, error: { kind: 'refused', status: 400, message } })

function fakeApi(answers: Partial<Record<keyof SetupApi, Result<unknown>>> = {}) {
  const calls: string[] = []
  const api: SetupApi = {
    setupRepo: async (id, url, branch) => { calls.push(`repo ${id} ${url} ${branch ?? '-'}`); return (answers.setupRepo ?? { ok: true, value: { message: 'Cloned' } }) as Result<{ message: string }> },
    setAgent: async (id, agent) => { calls.push(`agent ${id} ${agent}`); return answers.setAgent ?? good },
    setPrompt: async (id, text, name) => { calls.push(`prompt ${id} ${name} ${text}`); return answers.setPrompt ?? good },
    setFrontMatter: async (id, on) => { calls.push(`front-matter ${id} ${on}`); return answers.setFrontMatter ?? good },
    remember: async (url) => { calls.push(`remember ${url}`); return answers.remember ?? good },
    clearAgent: async (id) => { calls.push(`no-agent ${id}`); return answers.clearAgent ?? good },
  }
  return { api, calls }
}

const plain: SessionSetup = { repo: null, agent: null, agentFile: null, frontMatter: true }

it('a session with nothing to set up needs nothing done', () => {
  expect(needsSetup(plain)).toBe(false)
  expect(needsSetup({ ...plain, agent: 'coder' })).toBe(false)
  expect(needsSetup({ ...plain, repo: { url: 'https://h/r', branch: '' } })).toBe(true)
  expect(needsSetup({ ...plain, frontMatter: false })).toBe(true)
  expect(needsSetup({ ...plain, agentFile: { name: 'a.md', content: 'x' } })).toBe(true)
})

it('clones, remembers the address, puts back the agent the person chose, then turns off the guidance', async () => {
  const { api, calls } = fakeApi()
  const r = await prepareSession(api, 's1', { repo: { url: 'git://h/r', branch: 'dev' }, agent: 'coder', agentFile: null, frontMatter: false })
  expect(r.ok).toBe(true)
  expect(calls).toEqual(['repo s1 git://h/r dev', 'remember git://h/r', 'agent s1 coder', 'front-matter s1 false'])
})

it("without a chosen agent the repository's own agent stays; the guidance left on needs no call", async () => {
  const { api, calls } = fakeApi()
  await prepareSession(api, 's1', { ...plain, repo: { url: 'git://h/r', branch: '' } })
  expect(calls).toEqual(['repo s1 git://h/r -', 'remember git://h/r'])
})

it('an agent file is used instead of any agent', async () => {
  const { api, calls } = fakeApi()
  await prepareSession(api, 's1', { ...plain, repo: { url: 'git://h/r', branch: '' }, agentFile: { name: 'one.md', content: 'You review.' } })
  expect(calls).toEqual(['repo s1 git://h/r -', 'remember git://h/r', 'prompt s1 one.md You review.'])
})

it('a clone that fails stops there and says which repository and why', async () => {
  const { api, calls } = fakeApi({ setupRepo: no('clone failed: no such host') })
  const r = await prepareSession(api, 's1', { repo: { url: 'git://h/r', branch: '' }, agent: 'coder', agentFile: null, frontMatter: false })
  expect(r).toMatchObject({ ok: false, error: { message: "Seal couldn't set up git://h/r: clone failed: no such host" } })
  expect(calls).toEqual(['repo s1 git://h/r -'])
})

it('a failed later step is reported; a failure to remember the address is not', async () => {
  const agent = fakeApi({ setAgent: no('unknown agent'), remember: no('x') })
  expect(await prepareSession(agent.api, 's1', { ...plain, repo: { url: 'git://h/r', branch: '' }, agent: 'coder' }))
    .toMatchObject({ ok: false, error: { message: "Seal couldn't switch to the agent coder: unknown agent" } })
  const file = fakeApi({ setPrompt: no('session not found') })
  expect(await prepareSession(file.api, 's1', { ...plain, agentFile: { name: 'one.md', content: 'x' } }))
    .toMatchObject({ ok: false, error: { message: "Seal couldn't use the agent file one.md: session not found" } })
  const fm = fakeApi({ setFrontMatter: no('bad body') })
  expect(await prepareSession(fm.api, 's1', { ...plain, frontMatter: false }))
    .toMatchObject({ ok: false, error: { message: "Seal couldn't leave out its guidance and skills: bad body" } })
})

it('no agent is asked for after the clone, since Seal or the repository would otherwise bind one', async () => {
  expect(needsSetup({ ...plain, noAgent: true })).toBe(true)
  const bare = fakeApi()
  await prepareSession(bare.api, 's1', { ...plain, noAgent: true })
  expect(bare.calls).toEqual(['no-agent s1'])
  const repo = fakeApi()
  await prepareSession(repo.api, 's1', { ...plain, noAgent: true, repo: { url: 'git://h/r', branch: '' } })
  expect(repo.calls).toEqual(['repo s1 git://h/r -', 'remember git://h/r', 'no-agent s1'])
  const failed = fakeApi({ clearAgent: no('session not found') })
  expect(await prepareSession(failed.api, 's1', { ...plain, noAgent: true }))
    .toMatchObject({ ok: false, error: { message: "Seal couldn't run the session without an agent: session not found" } })
})
