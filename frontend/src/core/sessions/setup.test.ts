import type { Result } from '../api/client'
import { agentFileFrom, needsSetup, PASTED_AGENT, prepareSession, setupFor, type SessionSetup, type SetupApi } from './setup'

const good: Result<unknown> = { ok: true, value: null }
const no = (message: string): Result<never> => ({ ok: false, error: { kind: 'refused', status: 400, message } })

function fakeApi(answers: Partial<Record<keyof SetupApi, Result<unknown>>> = {}) {
  const calls: string[] = []
  const api: SetupApi = {
    setupRepo: async (id, url, branch) => { calls.push(`repo ${id} ${url} ${branch ?? '-'}`); return (answers.setupRepo ?? { ok: true, value: { message: 'Cloned' } }) as Result<{ message: string }> },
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

it('turns off the guidance before it clones, so the prompt recorded with the clone is right; then remembers the address', async () => {
  const { api, calls } = fakeApi()
  const r = await prepareSession(api, 's1', { repo: { url: 'git://h/r', branch: 'dev' }, agent: null, agentFile: null, frontMatter: false })
  expect(r.ok).toBe(true)
  expect(calls).toEqual(['front-matter s1 false', 'repo s1 git://h/r dev', 'remember git://h/r'])
})

it("without a chosen agent the repository's own agent stays; the guidance left on needs no call", async () => {
  const { api, calls } = fakeApi()
  await prepareSession(api, 's1', { ...plain, repo: { url: 'git://h/r', branch: '' } })
  expect(calls).toEqual(['repo s1 git://h/r -', 'remember git://h/r'])
})

it('an agent file is used instead of any agent, and is in place before a clone', async () => {
  const { api, calls } = fakeApi()
  await prepareSession(api, 's1', { ...plain, agentFile: { name: 'one.md', content: 'You review.' } })
  expect(calls).toEqual(['prompt s1 one.md You review.'])
  const repo = fakeApi()
  await prepareSession(repo.api, 's1', { ...plain, repo: { url: 'git://h/r', branch: '' }, agentFile: { name: 'one.md', content: 'You review.' } })
  expect(repo.calls).toEqual(['prompt s1 one.md You review.', 'repo s1 git://h/r -', 'remember git://h/r'])
})

it('a clone that fails stops there and says which repository and why', async () => {
  const { api, calls } = fakeApi({ setupRepo: no('clone failed: no such host') })
  const r = await prepareSession(api, 's1', { repo: { url: 'git://h/r', branch: '' }, agent: null, agentFile: null, frontMatter: false })
  expect(r).toMatchObject({ ok: false, error: { message: "Seal couldn't set up git://h/r: clone failed: no such host" } })
  expect(calls).toEqual(['front-matter s1 false', 'repo s1 git://h/r -'])
})

it('a failed later step is reported; a failure to remember the address is not', async () => {
  const remembered = fakeApi({ remember: no('x') })
  expect(await prepareSession(remembered.api, 's1', { ...plain, repo: { url: 'git://h/r', branch: '' }, agent: 'coder' })).toMatchObject({ ok: true })
  const file = fakeApi({ setPrompt: no('session not found') })
  expect(await prepareSession(file.api, 's1', { ...plain, agentFile: { name: 'one.md', content: 'x' } }))
    .toMatchObject({ ok: false, error: { message: "Seal couldn't use the agent file one.md: session not found" } })
  const fm = fakeApi({ setFrontMatter: no('bad body') })
  expect(await prepareSession(fm.api, 's1', { ...plain, frontMatter: false }))
    .toMatchObject({ ok: false, error: { message: "Seal couldn't leave out its guidance and skills: bad body" } })
})

it('no agent is asked for before the clone, so the repository does not bind its own', async () => {
  expect(needsSetup({ ...plain, noAgent: true })).toBe(true)
  const bare = fakeApi()
  await prepareSession(bare.api, 's1', { ...plain, noAgent: true })
  expect(bare.calls).toEqual(['no-agent s1'])
  const repo = fakeApi()
  await prepareSession(repo.api, 's1', { ...plain, noAgent: true, repo: { url: 'git://h/r', branch: '' } })
  expect(repo.calls).toEqual(['no-agent s1', 'repo s1 git://h/r -', 'remember git://h/r'])
  const failed = fakeApi({ clearAgent: no('session not found') })
  expect(await prepareSession(failed.api, 's1', { ...plain, noAgent: true }))
    .toMatchObject({ ok: false, error: { message: "Seal couldn't run the session without an agent: session not found" } })
})

it("with a repository, an agent from Settings or None chosen is what the session runs; an agent file is not sent", () => {
  const repo = { url: ' git://h/r ', branch: 'dev' }
  expect(setupFor({ repo, agent: 'coder', noAgent: false, agentFile: { name: 'one.md', content: 'x' }, frontMatter: false }))
    .toEqual({ repo: { url: 'git://h/r', branch: 'dev' }, agent: 'coder', noAgent: false, agentFile: null, frontMatter: false })
  expect(setupFor({ repo, agent: null, noAgent: true, agentFile: null, frontMatter: true }))
    .toMatchObject({ agent: null, noAgent: true })
})

it("with a repository and no agent chosen, the repository's own agent is used", () => {
  expect(setupFor({ repo: { url: 'git://h/r', branch: '' }, agent: null, noAgent: false, agentFile: null, frontMatter: true }))
    .toEqual({ repo: { url: 'git://h/r', branch: '' }, agent: null, noAgent: false, agentFile: null, frontMatter: true })
})

it('with a repository, None is set before the clone so the repository does not bring its agent back', async () => {
  const { api, calls } = fakeApi()
  await prepareSession(api, 's1', setupFor({ repo: { url: 'git://h/r', branch: '' }, agent: null, noAgent: true, agentFile: null, frontMatter: true }))
  expect(calls).toEqual(['no-agent s1', 'repo s1 git://h/r -', 'remember git://h/r'])
})

it('without a repository, the agent, None or agent file chosen are what the session runs', () => {
  expect(setupFor({ repo: null, agent: 'coder', noAgent: false, agentFile: null, frontMatter: true }))
    .toEqual({ repo: null, agent: 'coder', noAgent: false, agentFile: null, frontMatter: true })
  // None is kept only when no agent file replaces the agent anyway; an agent file wins over a chosen agent.
  expect(setupFor({ repo: null, agent: null, noAgent: true, agentFile: null, frontMatter: true }))
    .toMatchObject({ agent: null, noAgent: true })
  expect(setupFor({ repo: null, agent: 'coder', noAgent: true, agentFile: { name: 'a.md', content: 'x' }, frontMatter: true }))
    .toMatchObject({ agent: null, noAgent: false, agentFile: { name: 'a.md' } })
})

it('an agent definition, from a file or pasted, is used as it is; an empty one is refused with the reason', () => {
  expect(agentFileFrom('one.md', 'You review.\n')).toEqual({ ok: true, file: { name: 'one.md', content: 'You review.\n' } })
  expect(agentFileFrom(PASTED_AGENT, '---\nid: x\n---\nYou review.')).toEqual({ ok: true, file: { name: PASTED_AGENT, content: '---\nid: x\n---\nYou review.' } })
  expect(agentFileFrom('one.md', ' \n')).toEqual({ ok: false, problem: "one.md is empty, so it can't be the agent's prompt." })
  expect(agentFileFrom(PASTED_AGENT, '')).toEqual({ ok: false, problem: 'Paste the agent definition first.' })
})
