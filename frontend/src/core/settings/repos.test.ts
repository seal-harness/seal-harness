import type { Repo } from '../api/repos'
import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest } from '../ports'
import { createReposPage, newRepoBody, newRepoProblem, repoChangeBody, splitAddress } from './repos'

const tick = () => new Promise((done) => setTimeout(done))

const wire = (id: string, kind = 'deploy_key', url = `git@github.com:acme/${id}.git`) => ({
  id, url, vcs_kind: 'github', credential: { kind, vault_key: `seal-${kind}-${id}` }, deploy_key_public: kind === 'deploy_key' ? 'ssh-ed25519 AAAA' : null, keyfile_path: null,
})

const repo = (id: string, extra: Partial<Repo> = {}): Repo => ({
  id, url: `git@github.com:acme/${id}.git`, vcsKind: 'github', signIn: 'deploy_key', vaultKey: `seal-deploy_key-${id}`, username: null, publicKey: null, ...extra,
})

it('splits a stored or pasted address into host, owner and name', () => {
  expect(splitAddress('git@github.com:seal-harness/seal-harness.git')).toEqual({ host: 'github.com', owner: 'seal-harness', name: 'seal-harness', ssh: true })
  expect(splitAddress('https://github.com/acme/docs.site')).toEqual({ host: 'github.com', owner: 'acme', name: 'docs.site', ssh: false })
  expect(splitAddress(' github.com/acme/tools/ ')).toEqual({ host: 'github.com', owner: 'acme', name: 'tools', ssh: false })
  expect(splitAddress('not an address')).toBeNull()
})

it('a new repository whose id is taken is refused, because Seal would replace the old one and its key', () => {
  const f = { host: 'github.com', owner: 'other', name: 'tools', signIn: 'pat' as const, username: '', token: 'ghp_x' }
  expect(newRepoProblem(f, [repo('tools')])).toMatch(/already set up/)
  expect(newRepoProblem({ ...f, token: '  ' }, [])).toBe('Add the access token.')
  expect(newRepoProblem({ ...f, signIn: 'machine_user' }, [])).toMatch(/user name/)
  expect(newRepoProblem(f, [])).toBeNull()
})

it('a deploy key signs in over SSH and is made by Seal; a token signs in over HTTPS', () => {
  const base = { host: 'github.com', owner: 'acme', name: 'docs.site', username: '', token: '' }
  expect(newRepoBody({ ...base, signIn: 'deploy_key' })).toEqual({
    id: 'docs-site', url: 'git@github.com:acme/docs.site.git', vcs_kind: 'github',
    credential: { kind: 'deploy_key', vault_key: 'seal-deploy_key-docs-site' }, generate_key: true,
  })
  expect(newRepoBody({ ...base, signIn: 'machine_user', username: 'acme-bot', token: ' ghp_x ' })).toEqual({
    id: 'docs-site', url: 'https://github.com/acme/docs.site.git', vcs_kind: 'github',
    credential: { kind: 'machine_user', vault_key: 'seal-machine_user-docs-site', username: 'acme-bot' }, token: 'ghp_x',
  })
})

it('a save keeps the sign-in as stored, so Seal keeps the key', () => {
  const r = repo('tools', { signIn: 'pat', vaultKey: 'MY_TOKEN', url: 'https://github.com/acme/tools.git' })
  expect(repoChangeBody(r, { owner: 'acme', name: 'tools2', token: '' })).toEqual({
    url: 'https://github.com/acme/tools2.git', vcs_kind: 'github', credential: { kind: 'pat', vault_key: 'MY_TOKEN' },
  })
  expect(repoChangeBody(repo('k'), { owner: 'acme', name: 'k', token: 'ghp_ignored' })).not.toHaveProperty('token')
})

it('a token is sent once and never written to the tab; a failed removal keeps the row', async () => {
  const fake = createFakePorts()
  const stored: string[] = []
  const set = fake.ports.tabStore.set
  fake.ports.tabStore.set = (k, v) => { stored.push(`${k}=${v}`); set(k, v) }
  const rows = [wire('tools')]
  const reqs: HttpRequest[] = []
  fake.ports.http = (req) => {
    reqs.push(req)
    if (req.method === 'GET') return Promise.resolve({ status: 200, body: rows })
    if (req.method === 'DELETE') return Promise.resolve({ status: 500, body: { error: 'registry write failed' } })
    rows.push(wire('docs', 'pat', 'https://github.com/acme/docs.git'))
    return Promise.resolve({ status: 201, body: rows[1] })
  }
  const page = createReposPage(fake.ports)
  await tick()
  const made = await page.create({ host: 'github.com', owner: 'acme', name: 'docs', signIn: 'pat', username: '', token: 'ghp_secret_value' })
  expect(made.ok).toBe(true)
  expect(reqs.filter((r) => JSON.stringify(r.body ?? '').includes('ghp_secret_value'))).toHaveLength(1)
  expect(stored.join('\n')).not.toContain('ghp_secret_value')
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'docs' })
  const before = page.list.get()
  expect((await page.remove('tools')).ok).toBe(false)
  expect(page.list.get()).toBe(before)
})
