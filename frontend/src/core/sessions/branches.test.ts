import type { Result } from '../api/client'
import type { RepoBranches } from '../api/repos'
import { branchesFrom, branchPlaceholder, branchRows, createBranchLoader, type BranchList } from './branches'

const repo = (id: string, signIn: 'pat' | 'machine_user' | 'deploy_key' = 'pat') => ({
  id, url: `https://github.com/acme/${id}.git`, signIn, vaultKey: `seal-${signIn}-${id}`,
})

const ready = (branches: string[], defaultBranch: string | null = 'main', truncated = false): BranchList =>
  ({ phase: 'ready', branches, defaultBranch, truncated })

const texts = (list: BranchList, query = '', current = '') => branchRows(list, query, current).map((r) => `${r.kind}:${r.text}`)

describe('where the branches come from', () => {
  it('a token or bot-account repository from Settings is asked for its branches', () => {
    expect(branchesFrom([repo('docs')], 'https://github.com/acme/docs.git')).toEqual({ kind: 'ask', repo: repo('docs') })
    expect(branchesFrom([repo('bot', 'machine_user')], ' https://github.com/acme/bot.git ')).toEqual({ kind: 'ask', repo: repo('bot', 'machine_user') })
  })
  it('a deploy-key repository has no list', () => {
    expect(branchesFrom([repo('keyed', 'deploy_key')], 'https://github.com/acme/keyed.git')).toEqual({ kind: 'none', why: 'deploy-key' })
  })
  it('an address typed in, or no repository, has no list', () => {
    expect(branchesFrom([repo('docs')], 'git://127.0.0.1/e2e-repo')).toEqual({ kind: 'none', why: 'address' })
    expect(branchesFrom([repo('docs')], '')).toEqual({ kind: 'none', why: 'address' })
  })
})

describe('the rows under the branch box', () => {
  it('first the default branch, named when known, then every branch', () => {
    expect(texts(ready(['dev', 'main']))).toEqual(['default:Default (main)', 'heading:Branches', 'branch:dev', 'branch:main'])
  })
  it('while loading, the default and a note; nothing blocks typing', () => {
    expect(texts({ phase: 'loading' })).toEqual(['default:Default', 'note:Loading branches…'])
    expect(texts({ phase: 'loading' }, 'topic')).toEqual(['default:Default', 'heading:Use the name as typed', 'typed:topic', 'note:Loading branches…'])
  })
  it('a failed listing says why in fixed words and still takes a typed name', () => {
    expect(texts({ phase: 'failed', cause: 'token-rejected', repo: repo('docs') }, 'x')).toEqual([
      'default:Default', 'heading:Use the name as typed', 'typed:x',
      "note:Seal couldn't list the branches: GitHub rejected the token. It may have expired or been revoked. Type a new token and save it.",
    ])
    expect(texts({ phase: 'failed', cause: null })).toEqual(['default:Default', "note:Seal couldn't list the branches. You can still type a name."])
    expect(texts({ phase: 'failed', cause: 'no-such-cause', repo: repo('docs') })).toEqual(['default:Default', "note:Seal couldn't list the branches: Seal could not check this repository."])
  })
  it('a deploy-key repository explains why there is no list', () => {
    expect(texts({ phase: 'none', why: 'deploy-key' })).toEqual(['default:Default', 'note:Seal lists branches only for repositories that sign in with a token. Type a name.'])
  })
  it('an address typed in offers the default and the name as typed, with no note', () => {
    expect(texts({ phase: 'none', why: 'address' })).toEqual(['default:Default'])
    expect(texts({ phase: 'none', why: 'address' }, 'dev')).toEqual(['default:Default', 'heading:Use the name as typed', 'typed:dev'])
  })
  it('typing narrows the branches; a name not listed can be used as typed when Seal takes it', () => {
    expect(texts(ready(['dev', 'main', 'feature/devtools']), 'dev')).toEqual(['default:Default (main)', 'heading:Branches', 'branch:dev', 'branch:feature/devtools'])
    expect(texts(ready(['dev', 'main']), 'topic')).toEqual(['default:Default (main)', 'heading:Use the name as typed', 'typed:topic'])
    expect(texts(ready(['dev', 'main']), 'bad..name')).toEqual(['default:Default (main)'])
  })
  it('the box showing the current choice still lists everything', () => {
    expect(texts(ready(['dev', 'main']), 'dev', 'dev')).toEqual(['default:Default (main)', 'heading:Branches', 'branch:dev', 'branch:main'])
  })
  it('a list cut short says so', () => {
    expect(texts(ready(['a'], null, true))).toEqual(['default:Default', 'heading:Branches', 'branch:a', 'note:Only the first 1 branches are listed. Type the name of any other.'])
  })
  it('an empty repository says it has none yet', () => {
    expect(texts(ready([], null))).toEqual(['default:Default', 'note:The repository has no branches yet.'])
  })
})

it('the empty box names the default branch once it is known', () => {
  expect(branchPlaceholder(ready(['dev', 'main']))).toBe('Default (main)')
  expect(branchPlaceholder(ready(['dev'], null))).toBe('Default')
  expect(branchPlaceholder({ phase: 'loading' })).toBe('Default')
})

describe('the branch loader', () => {
  type Answer = Result<RepoBranches>
  function harness() {
    const calls: { id: string; answer: (a: Answer) => void }[] = []
    const loader = createBranchLoader((id) => new Promise<Answer>((resolve) => { calls.push({ id, answer: resolve }) }))
    return { loader, calls }
  }
  const tick = () => new Promise((done) => setTimeout(done))

  it('asks once when a repository is picked and shows what came back', async () => {
    const { loader, calls } = harness()
    expect(loader.get()).toEqual({ phase: 'none', why: 'address' })
    loader.show({ kind: 'ask', repo: repo('docs') })
    expect(loader.get()).toEqual({ phase: 'loading' })
    loader.show({ kind: 'ask', repo: repo('docs') })
    expect(calls.map((c) => c.id)).toEqual(['docs'])
    calls[0]!.answer({ ok: true, value: { ok: true, branches: ['main'], defaultBranch: 'main', truncated: false } })
    await tick()
    expect(loader.get()).toEqual(ready(['main']))
    loader.show({ kind: 'ask', repo: repo('docs') })
    expect(calls).toHaveLength(1)
  })

  it('an answer for a repository no longer picked is dropped', async () => {
    const { loader, calls } = harness()
    loader.show({ kind: 'ask', repo: repo('docs') })
    loader.show({ kind: 'ask', repo: repo('wiki') })
    calls[0]!.answer({ ok: true, value: { ok: true, branches: ['old'], defaultBranch: null, truncated: false } })
    await tick()
    expect(loader.get()).toEqual({ phase: 'loading' })
    calls[1]!.answer({ ok: true, value: { ok: false, cause: 'not-found' } })
    await tick()
    expect(loader.get()).toEqual({ phase: 'failed', cause: 'not-found', repo: repo('wiki') })
  })

  it('a request that failed is a failure without a cause; picking the repository again asks again', async () => {
    const { loader, calls } = harness()
    loader.show({ kind: 'ask', repo: repo('docs') })
    calls[0]!.answer({ ok: false, error: { kind: 'unknown', message: 'offline' } })
    await tick()
    expect(loader.get()).toEqual({ phase: 'failed', cause: null })
    loader.show({ kind: 'ask', repo: repo('docs') })
    expect(calls.map((c) => c.id)).toEqual(['docs', 'docs'])
  })

  it('a locked vault says so', async () => {
    const { loader, calls } = harness()
    loader.show({ kind: 'ask', repo: repo('docs') })
    calls[0]!.answer({ ok: false, error: { kind: 'failed', status: 500, message: 'vault locked', code: 'vault_locked' } })
    await tick()
    expect(loader.get()).toEqual({ phase: 'failed', cause: 'vault-locked', repo: repo('docs') })
    expect(texts(loader.get())).toEqual(['default:Default', "note:Seal couldn't list the branches: the vault is locked. You can still type a name."])
  })

  it('no list needs no request', () => {
    const { loader, calls } = harness()
    loader.show({ kind: 'none', why: 'deploy-key' })
    expect(loader.get()).toEqual({ phase: 'none', why: 'deploy-key' })
    expect(calls).toEqual([])
  })
})
