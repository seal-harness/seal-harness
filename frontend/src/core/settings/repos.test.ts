import type { Repo } from '../api/repos'
import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest } from '../ports'
import {
  SEAL_VAULT_KEYS, checkBlocked, checkFailureSentence, checkPassDetail, createReposPage, emptyNewRepo, formOfRepo, idTaken, newRepoBody, newRepoId, newRepoProblem, repoChangeBody, repoDrift, repoOnReload, signInChangeBody, signInChangeProblem, splitAddress, tokenNameProblem, wizardRepoBody, wizardRepoProblem, type NewRepoForm,
} from './repos'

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

it('a new repository starts on the token sign-in, so the form asks for a token and not for a key', () => {
  const f = { ...emptyNewRepo(), owner: 'acme', name: 'docs' }
  expect(f.signIn).toBe('pat')
  expect(newRepoProblem(f, [])).toBe('Add the access token, or choose a stored secret.')
  expect(newRepoBody(f, [])).not.toHaveProperty('generate_key')
  expect(newRepoBody({ ...f, token: 'ghp_x' }, [])).toMatchObject({ credential: { kind: 'pat', vault_key: 'seal-pat-docs' }, token: 'ghp_x' })
})

it('a new repository whose id is taken is refused, because Seal would replace the old one and its key', () => {
  const f = { host: 'github.com', owner: 'other', name: 'tools', signIn: 'pat' as const, username: '', token: 'ghp_x', id: 'tools', secret: '' }
  expect(newRepoProblem(f, [repo('tools')])).toMatch(/already set up/)
  expect(newRepoProblem({ ...f, token: '  ' }, [])).toBe('Add the access token, or choose a stored secret.')
  expect(newRepoProblem({ ...f, signIn: 'machine_user' }, [])).toMatch(/user name/)
  expect(newRepoProblem(f, [])).toBeNull()
  expect(newRepoProblem({ ...f, id: 'has space' }, [])).toMatch(/letters, digits/)
})

it('a second repository with the same name under another owner gets its own name in Seal, which can be changed', () => {
  const f = { ...emptyNewRepo(), owner: 'other', name: 'tools', signIn: 'pat' as const, token: 'ghp_x' }
  expect(newRepoId(f, [])).toBe('tools')
  expect(idTaken(f, [])).toBe(false)
  expect(newRepoId(f, [repo('tools')])).toBe('other-tools')
  expect(idTaken(f, [repo('tools')])).toBe(true)
  expect(newRepoProblem(f, [repo('tools')])).toBeNull()
  expect(newRepoBody(f, [repo('tools')])).toMatchObject({ id: 'other-tools', credential: { vault_key: 'seal-pat-other-tools' } })
  expect(newRepoId({ ...f, id: ' tools-fork ' }, [repo('tools')])).toBe('tools-fork')
  expect(newRepoProblem({ ...f, id: 'tools' }, [repo('tools')])).toMatch(/already set up/)
})

it('a token already in the vault can be used instead of pasting it again', () => {
  const f = { ...emptyNewRepo(), owner: 'acme', name: 'tools', signIn: 'pat' as const, secret: 'GH_PAT' }
  expect(newRepoProblem(f, [])).toBeNull()
  expect(newRepoBody(f, [])).toEqual({
    id: 'tools', url: 'https://github.com/acme/tools.git', vcs_kind: 'github', credential: { kind: 'pat', vault_key: 'GH_PAT' },
  })
  expect(newRepoBody({ ...f, signIn: 'machine_user', username: 'bot', token: 'ignored' }, [])).toEqual({
    id: 'tools', url: 'https://github.com/acme/tools.git', vcs_kind: 'github', credential: { kind: 'machine_user', vault_key: 'GH_PAT', username: 'bot' },
  })
  expect(newRepoBody({ ...f, signIn: 'deploy_key' }, [])).toMatchObject({ credential: { vault_key: 'seal-deploy_key-tools' }, generate_key: true })
})

it('the page reads the names of stored secrets once, for the stored-secret choice', async () => {
  const fake = createFakePorts()
  fake.ports.http = (req: HttpRequest) => {
    fake.requests.push(req)
    return Promise.resolve({ status: 200, body: req.path === '/api/secrets' ? ['GH_PAT', 'OTHER'] : [] })
  }
  const page = createReposPage(fake.ports)
  page.loadSecretNames()
  page.loadSecretNames()
  await tick()
  expect(page.secretNames.get()).toEqual(['GH_PAT', 'OTHER'])
  expect(fake.requests.filter((q) => q.path === '/api/secrets')).toHaveLength(1)
})

it('a deploy key signs in over SSH and is made by Seal; a token signs in over HTTPS', () => {
  const base = { host: 'github.com', owner: 'acme', name: 'docs.site', username: '', token: '', id: null, secret: '' }
  expect(newRepoBody({ ...base, signIn: 'deploy_key' }, [])).toEqual({
    id: 'docs-site', url: 'git@github.com:acme/docs.site.git', vcs_kind: 'github',
    credential: { kind: 'deploy_key', vault_key: 'seal-deploy_key-docs-site' }, generate_key: true,
  })
  expect(newRepoBody({ ...base, signIn: 'machine_user', username: 'acme-bot', token: ' ghp_x ' }, [])).toEqual({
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
    if (req.path.endsWith('/check')) return Promise.resolve({ status: 200, body: { ok: true, how: 'https', latencyMs: 80 } })
    rows.push(wire('docs', 'pat', 'https://github.com/acme/docs.git'))
    return Promise.resolve({ status: 201, body: rows[1] })
  }
  const page = createReposPage(fake.ports)
  await tick()
  const made = await page.create({ host: 'github.com', owner: 'acme', name: 'docs', signIn: 'pat', username: '', token: 'ghp_secret_value', id: null, secret: '' })
  expect(made.ok).toBe(true)
  expect(reqs.filter((r) => JSON.stringify(r.body ?? '').includes('ghp_secret_value'))).toHaveLength(1)
  expect(stored.join('\n')).not.toContain('ghp_secret_value')
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'docs' })
  const before = page.list.get()
  expect((await page.remove('tools')).ok).toBe(false)
  expect(page.list.get()).toBe(before)
})

it('an open repository follows a reload until it is edited, then keeps the form', () => {
  const base = repo('docs')
  const moved = repo('docs', { url: 'git@github.com:elsewhere/docs.git' })
  expect(repoOnReload(base, formOfRepo(base), moved)).toEqual({ base: moved, form: formOfRepo(moved) })
  const typed = { ...formOfRepo(base), owner: 'mine' }
  expect(repoOnReload(base, typed, moved)).toEqual({ base, form: typed })
})

it('a repository changed elsewhere while its form is edited is a conflict, unless nothing is edited or both agree', () => {
  const base = repo('docs')
  const moved = repo('docs', { url: 'git@github.com:elsewhere/docs.git' })
  const typed = { ...formOfRepo(base), owner: 'mine' }
  expect(repoDrift(base, formOfRepo(base), moved)).toBe('none')
  expect(repoDrift(base, typed, repo('docs', { publicKey: 'ssh-ed25519 NEW' }))).toBe('none')
  expect(repoDrift(base, typed, moved)).toBe('changed')
  expect(repoDrift(base, { ...formOfRepo(base), owner: 'elsewhere' }, moved)).toBe('none')
  const pat = repo('docs', { signIn: 'pat', url: 'https://github.com/acme/docs.git' })
  expect(repoDrift(pat, { ...formOfRepo(pat), token: 'ghp_new' }, { ...pat, url: 'https://github.com/other/docs.git' })).toBe('changed')
})

it('save refuses a form whose repository changed elsewhere since it started', async () => {
  const fake = createFakePorts()
  fake.ports.http = (req: HttpRequest) => { fake.requests.push(req); return Promise.resolve({ status: 200, body: [wire('docs', 'deploy_key', 'git@github.com:elsewhere/docs.git')] }) }
  const page = createReposPage(fake.ports)
  await tick()
  const base = repo('docs', { publicKey: 'ssh-ed25519 AAAA' })
  const r = await page.save('docs', { ...formOfRepo(base), owner: 'mine' }, base)
  expect(r).toMatchObject({ ok: false, error: { kind: 'refused' } })
  expect(fake.requests.map((q) => q.method)).toEqual(['GET'])
})

/** A gateway that lists `listed` and answers /api/health with `features`; `put` answers a change. */
function signInGateway(features: string[] | undefined, put: () => { status: number; body: unknown }) {
  const fake = createFakePorts()
  fake.ports.http = (req: HttpRequest) => {
    fake.requests.push(req)
    if (req.path === '/api/health') return Promise.resolve({ status: 200, body: features === undefined ? { status: 'ok' } : { status: 'ok', features } })
    if (req.method === 'GET') return Promise.resolve({ status: 200, body: [wire('docs', 'pat', 'https://github.com/acme/docs.git')] })
    return Promise.resolve(put())
  }
  return fake
}

const toBot = { kind: 'machine_user' as const, username: 'seal-bot', token: ' ghp_new ' }

it('a sign-in change is offered only when the server lists repo-signin-safe; otherwise nothing is sent', async () => {
  for (const features of [undefined, ['seq', 'versions']]) {
    const fake = signInGateway(features, () => ({ status: 200, body: {} }))
    const page = createReposPage(fake.ports)
    page.checkSignInChange()
    await tick()
    expect(page.signInChange.get()).toBe('not-offered')
    expect(await page.changeSignIn('docs', toBot)).toMatchObject({ ok: false, error: { kind: 'refused' } })
    expect(fake.requests.filter((q) => q.method === 'PUT')).toEqual([])
  }
})

it('a sign-in change sends the new sign-in with its token under its own secret, in one request', async () => {
  const fake = signInGateway(['repo-signin-safe'], () => ({ status: 200, body: { ...wire('docs', 'machine_user', 'https://github.com/acme/docs.git'), credential: { kind: 'machine_user', vault_key: 'seal-machine_user-docs', username: 'seal-bot' } } }))
  const page = createReposPage(fake.ports)
  page.checkSignInChange()
  await tick()
  expect(page.signInChange.get()).toBe('offered')
  expect((await page.changeSignIn('docs', toBot)).ok).toBe(true)
  expect(fake.requests.filter((q) => q.method === 'PUT')).toEqual([expect.objectContaining({
    path: '/api/repos/docs',
    body: { url: 'https://github.com/acme/docs.git', vcs_kind: 'github', credential: { kind: 'machine_user', vault_key: 'seal-machine_user-docs', username: 'seal-bot' }, token: 'ghp_new' },
  })])
  expect(page.list.get().data![0]).toMatchObject({ signIn: 'machine_user', username: 'seal-bot' })
})

it('a sign-in change that fails on the server is reported as not done, and the list keeps the old sign-in', async () => {
  const fake = signInGateway(['repo-signin-safe'], () => ({ status: 500, body: { error: 'vault put failed', code: 'internal' } }))
  const page = createReposPage(fake.ports)
  page.checkSignInChange()
  await tick()
  expect(await page.changeSignIn('docs', toBot)).toMatchObject({ ok: false, error: { kind: 'failed' } })
  expect(page.list.get().data![0]).toMatchObject({ signIn: 'pat', vaultKey: 'seal-pat-docs' })
})

it('a bot account can be changed to another bot account, with its token', () => {
  const bot = repo('docs', { signIn: 'machine_user', username: 'old-bot', url: 'https://github.com/acme/docs.git', vaultKey: 'seal-machine_user-docs' })
  expect(signInChangeProblem(bot, { kind: 'machine_user', username: 'old-bot', token: 'x' })).toMatch(/new bot account/)
  expect(signInChangeProblem(bot, { kind: 'machine_user', username: 'new-bot', token: 'x' })).toBeNull()
  expect(signInChangeBody(bot, { kind: 'machine_user', username: ' new-bot ', token: ' x ' })).toEqual({
    url: 'https://github.com/acme/docs.git', vcs_kind: 'github', credential: { kind: 'machine_user', vault_key: 'seal-machine_user-docs', username: 'new-bot' }, token: 'x',
  })
})

it('changing only the bot account keeps the stored token when no new one is typed', () => {
  const bot = repo('docs', { signIn: 'machine_user', username: 'old-bot', url: 'https://github.com/acme/docs.git', vaultKey: 'GH_BOT' })
  expect(signInChangeProblem(bot, { kind: 'machine_user', username: 'new-bot', token: '' })).toBeNull()
  expect(signInChangeProblem(bot, { kind: 'machine_user', username: 'new-bot', token: ' ' })).toMatch(/only spaces/)
  expect(signInChangeBody(bot, { kind: 'machine_user', username: ' new-bot ', token: '' })).toEqual({
    url: 'https://github.com/acme/docs.git', vcs_kind: 'github', credential: { kind: 'machine_user', vault_key: 'GH_BOT', username: 'new-bot' },
  })
})

it('a sign-in change needs the other sign-in, a bot name for a bot account, and a token', () => {
  const pat = repo('docs', { signIn: 'pat', url: 'https://github.com/acme/docs.git', vaultKey: 'seal-pat-docs' })
  expect(signInChangeProblem(pat, { kind: 'pat', username: '', token: 'x' })).toMatch(/other way/)
  expect(signInChangeProblem(pat, { kind: 'machine_user', username: ' ', token: 'x' })).toMatch(/user name/)
  expect(signInChangeProblem(pat, { kind: 'machine_user', username: 'bot', token: ' ' })).toMatch(/access token/)
  expect(signInChangeProblem(pat, toBot)).toBeNull()
})

/** A gateway with the given rows that answers every access check with `answer`, counting the checks. */
function checkGateway(rows: unknown[], answer: () => Promise<{ status: number; body: unknown }>) {
  const fake = createFakePorts()
  fake.ports.http = (req: HttpRequest) => {
    fake.requests.push(req)
    if (req.path.endsWith('/check')) return answer()
    if (req.method === 'GET') return Promise.resolve({ status: 200, body: rows })
    if (req.method === 'POST') return Promise.resolve({ status: 201, body: rows[rows.length - 1] })
    return Promise.resolve({ status: 200, body: rows[0] })
  }
  const checks = () => fake.requests.filter((q) => q.path.endsWith('/check')).map((q) => `${q.method} ${q.path}`)
  return { fake, checks }
}

const passed = () => Promise.resolve({ status: 200, body: { ok: true, how: 'https', latencyMs: 120 } })

it('adding a token repository checks access right away; adding a deploy-key repository does not', async () => {
  const { fake, checks } = checkGateway([wire('docs', 'pat', 'https://github.com/acme/docs.git')], passed)
  const page = createReposPage(fake.ports)
  await tick()
  await page.create({ ...emptyNewRepo(), owner: 'acme', name: 'docs', signIn: 'pat', token: 'ghp_x' })
  await tick()
  expect(checks()).toEqual(['POST /api/repos/docs/check'])
  expect(page.checks.get().docs).toEqual({ phase: 'done', result: { ok: true, how: 'https', latencyMs: 120 } })

  const keyed = checkGateway([wire('tools')], passed)
  const keyPage = createReposPage(keyed.fake.ports)
  await tick()
  await keyPage.create({ ...emptyNewRepo(), owner: 'acme', name: 'tools', signIn: 'deploy_key' })
  await tick()
  expect(keyed.checks()).toEqual([])
})

it('a failed check never undoes the add: the repository is stored and the cause is kept', async () => {
  const { fake } = checkGateway([wire('docs', 'pat', 'https://github.com/acme/docs.git')], () => Promise.resolve({ status: 200, body: { ok: false, cause: 'token-rejected', error: 'GitHub rejected the token' } }))
  const page = createReposPage(fake.ports)
  await tick()
  const made = await page.create({ ...emptyNewRepo(), owner: 'acme', name: 'docs', signIn: 'pat', token: 'ghp_x' })
  await tick()
  expect(made.ok).toBe(true)
  expect(page.checks.get().docs).toEqual({ phase: 'done', result: { ok: false, cause: 'token-rejected' } })
})

it('a save that changes the token or the address checks again; a save that changes nothing else does not', async () => {
  const { fake, checks } = checkGateway([wire('docs', 'pat', 'https://github.com/acme/docs.git')], passed)
  const page = createReposPage(fake.ports)
  await tick()
  const docs = page.list.get().data?.[0]
  if (!docs) throw new Error('no row')
  await page.save('docs', { ...formOfRepo(docs), token: 'ghp_new' })
  await tick()
  expect(checks()).toHaveLength(1)
  await page.save('docs', { ...formOfRepo(docs), owner: 'acme-docs' })
  await tick()
  expect(checks()).toHaveLength(2)
  await page.save('docs', formOfRepo(docs))
  await tick()
  expect(checks()).toHaveLength(2)
})

it('a deploy-key save is never checked on its own: its key may not be on GitHub yet', async () => {
  const { fake, checks } = checkGateway([wire('tools')], passed)
  const page = createReposPage(fake.ports)
  await tick()
  const tools = page.list.get().data?.[0]
  if (!tools) throw new Error('no row')
  await page.save('tools', { ...formOfRepo(tools), owner: 'other' })
  await tick()
  expect(checks()).toEqual([])
})

it('a second Test access while one runs is ignored', async () => {
  let answer: (v: { status: number; body: unknown }) => void = () => {}
  const { fake, checks } = checkGateway([wire('docs', 'pat', 'https://github.com/acme/docs.git')], () => new Promise((done) => { answer = done }))
  const page = createReposPage(fake.ports)
  await tick()
  const first = page.check('docs')
  const second = page.check('docs')
  expect(page.checks.get().docs).toEqual({ phase: 'checking' })
  answer({ status: 200, body: { ok: true, how: 'https', latencyMs: 5 } })
  await Promise.all([first, second])
  expect(checks()).toEqual(['POST /api/repos/docs/check'])
  expect(page.checks.get().docs).toMatchObject({ phase: 'done' })
})

it('a check with no usable answer says nothing was checked, never that the repository is readable', async () => {
  const { fake } = checkGateway([wire('docs', 'pat', 'https://github.com/acme/docs.git')], () => Promise.resolve({ status: 500, body: { error: 'vault locked — run /vault unlock', code: 'vault_locked' } }))
  const page = createReposPage(fake.ports)
  await tick()
  await page.check('docs')
  expect(page.checks.get().docs).toMatchObject({ phase: 'failed' })
})

it('Test access uses what is saved, so it waits for a typed token or address to be saved', () => {
  const docs = repo('docs', { url: 'https://github.com/acme/docs.git', signIn: 'pat', vaultKey: 'seal-pat-docs' })
  expect(checkBlocked(docs, formOfRepo(docs))).toBeNull()
  expect(checkBlocked(docs, { ...formOfRepo(docs), token: 'ghp_new' })).toBe('Test access uses the saved token. Save the new token first.')
  expect(checkBlocked(docs, { ...formOfRepo(docs), owner: 'other' })).toMatch(/saved address/)
})

it('every cause has its own fixed sentence; an unknown cause falls back and server text is never used', () => {
  const docs = repo('docs', { url: 'https://github.com/acme/docs.git', signIn: 'pat', vaultKey: 'seal-pat-docs' })
  const causes = ['token-rejected', 'not-found', 'forbidden', 'sso-required', 'rate-limited', 'moved', 'host-error', 'unexpected-answer', 'unreachable', 'timed-out', 'secret-missing', 'key-not-accepted', 'unsupported']
  const sentences = causes.map((c) => checkFailureSentence(c, docs))
  expect(new Set(sentences).size).toBe(causes.length)
  for (const s of sentences) expect(s).not.toBe('Seal could not check this repository.')
  expect(checkFailureSentence('not-found', docs)).toContain('acme/docs')
  expect(checkFailureSentence('secret-missing', docs)).toContain('seal-pat-docs')
  expect(checkFailureSentence('<b>GitHub said so</b>', docs)).toBe('Seal could not check this repository.')
  expect(checkFailureSentence('toString', docs)).toBe('Seal could not check this repository.')
  expect(checkPassDetail({ ok: true, how: 'https', latencyMs: 120 })).toBe('120 ms · over HTTPS')
  expect(checkPassDetail({ ok: true, how: 'ssh', latencyMs: 9 })).toBe('9 ms · over SSH')
})

// ── The wizard's Add form ───────────────────────────────────────────────────
// These are separate from Settings' builders on purpose: on this page a typed
// name means "store the token under this name", where Settings' `newRepoBody`
// reads a non-empty `secret` as "reuse a secret, send no token".

const wizardForm = (extra: Partial<NewRepoForm> = {}): NewRepoForm => ({
  ...emptyNewRepo(), signIn: 'pat', owner: 'acme', name: 'e2e-readable',
  token: 'ghp_e2e-readable', secret: 'github-pat', id: null, ...extra,
})

it('R1: the wizard sends the token AND names the secret, so one request stores and registers', () => {
  const body = wizardRepoBody(wizardForm())
  // The regression guard: a typed name on Settings' builder would OMIT `token`
  // (repos.ts:104), the server would take its "vault untouched" branch, and
  // every Add would land on `secret-missing`.
  expect(body.token).toBe('ghp_e2e-readable')
  expect(body.credential.kind).toBe('pat')
  expect(body.vcs_kind).toBe('github')
  expect(body.generate_key).toBeUndefined()
})

it('R2: the wizard uses the typed name verbatim, and the typed id when given', () => {
  expect(wizardRepoBody(wizardForm({ secret: 'my-github-pat' })).credential.vault_key).toBe('my-github-pat')
  // The id follows the repository name unless one was typed.
  expect(wizardRepoBody(wizardForm()).id).toBe('e2e-readable')
  expect(wizardRepoBody(wizardForm({ id: 'tools' })).id).toBe('tools')
  // Padded input is trimmed, as Settings trims it.
  expect(wizardRepoBody(wizardForm({ secret: '  spaced  ' })).credential.vault_key).toBe('spaced')
  // A PAT signs in over HTTPS.
  expect(wizardRepoBody(wizardForm()).url).toBe('https://github.com/acme/e2e-readable.git')
})

it('R4: Seal’s own vault keys cannot be used as the token name', () => {
  // Each name Seal itself reads is refused: a token stored under one would be
  // used as that credential (design §5.1).
  for (const name of SEAL_VAULT_KEYS) expect(tokenNameProblem(name)).toBe('That name is one of Seal’s own keys.')
  expect(tokenNameProblem('PROVIDER_APIKEY_local-vllm')).toBe('That name is one of Seal’s own keys.')
  expect(tokenNameProblem('TELEGRAM_BOT_TOKEN_work')).toBe('That name is one of Seal’s own keys.')
  // The vault slot is case-insensitive: `secretNameProblem` permits either case.
  expect(tokenNameProblem('telegram_bot_token')).toBe('That name is one of Seal’s own keys.')
  expect(tokenNameProblem('anthropic_api_key')).toBe('That name is one of Seal’s own keys.')
  // An ordinary name is fine, including ones that merely look similar.
  for (const ok of ['github-pat', 'GitHub-PAT', 'my-github-pat', 'github_pat_2', 'PAT']) expect(tokenNameProblem(ok)).toBeNull()
  // The charset rule still applies first.
  expect(tokenNameProblem('')).toBe('Add a name and a value.')
  expect(tokenNameProblem('has space')).toBe('A name uses only letters, digits, dashes and underscores.')
})

it('R5: the Add form says what is missing, one thing at a time', () => {
  expect(wizardRepoProblem(wizardForm())).toBeNull()
  expect(wizardRepoProblem(wizardForm({ owner: '' }))).toBe('Add an owner and a repository name.')
  expect(wizardRepoProblem(wizardForm({ name: '' }))).toBe('Add an owner and a repository name.')
  expect(wizardRepoProblem(wizardForm({ secret: 'ANTHROPIC_API_KEY' }))).toBe('That name is one of Seal’s own keys.')
  expect(wizardRepoProblem(wizardForm({ token: '   ' }))).toBe('Add the access token.')
  // A bad name is reported before a missing token: the name is what makes the
  // secret reusable, and fixing both at once is one edit.
  expect(wizardRepoProblem(wizardForm({ secret: 'bad name', token: '' }))).toBe('A name uses only letters, digits, dashes and underscores.')
})
