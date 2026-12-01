import type { Skill } from '../api/skills'
import { createFakePorts } from '../connection/fakePorts'
import type { Ports } from '../ports'
import { createSkillsPage, groupSkills, newSkillProblem, shortName, skillGroupProblem } from './skills'

const stored = (id: string, description = 'd', body = 'b'): Skill => ({ id, description, group: null, body, updatedAt: null })

/** Fake ports whose gateway answers with `reply`, recording requests and tab writes. */
function gateway(reply: (req: Parameters<Ports['http']>[0]) => { status: number; body: unknown }) {
  const fake = createFakePorts()
  const writes: string[] = []
  const set = fake.ports.tabStore.set
  fake.ports.tabStore.set = (k, v) => { writes.push(k); set(k, v) }
  fake.ports.http = (req) => { fake.requests.push(req); return Promise.resolve(reply(req)) }
  return { ...fake, writes }
}

const tick = () => new Promise((done) => setTimeout(done))

const sk = (id: string, group: string | null): Skill => ({ id, description: '', group, body: '', updatedAt: null })

it('groups skills: skills without a group first, then each group by name', () => {
  const groups = groupSkills([sk('b', 'Release'), sk('a', null), sk('c', 'General'), sk('d', 'Release'), sk('e', ' ')])
  expect(groups.map((g) => [g.label, g.skills.map((s) => s.id)])).toEqual([
    [null, ['a', 'e']],
    ['General', ['c']],
    ['Release', ['b', 'd']],
  ])
})

it('shows a grouped id without its group, and other ids whole', () => {
  expect(shortName(sk('release/changelog', 'release'))).toBe('changelog')
  expect(shortName(sk('user/release/changelog', 'release'))).toBe('changelog')
  expect(shortName(sk('user/plain', null))).toBe('plain')
  expect(shortName(sk('core/style', 'General'))).toBe('core/style')
  expect(shortName(sk('plain', null))).toBe('plain')
})

it('opening the page only reads', async () => {
  const g = gateway(() => ({ status: 200, body: [{ id: 'user/a', description: 'd', group: null, body: 'b', updated_at: null }] }))
  const page = createSkillsPage(g.ports)
  await tick()
  expect(page.list.get().phase).toBe('ready')
  expect(g.requests.map((r) => r.method)).toEqual(['GET'])
  expect(g.writes).toEqual([])
})

it('an edit back to the saved text leaves no draft', () => {
  const g = gateway(() => ({ status: 200, body: [] }))
  const page = createSkillsPage(g.ports)
  const s = stored('user/a')
  page.edit(s, { description: 'd', body: 'b2' })
  expect(page.drafts.get().items).toEqual({ 'user/a': { description: 'd', body: 'b2' } })
  page.edit(s, { description: 'd', body: 'b' })
  expect(page.drafts.get().items).toEqual({})
})

const wire = (id: string, description: string, body: string) => ({ id, description, group: 'release', body, updated_at: null })

it('save sends the full id with only the description and instructions, then shows what the gateway read back', async () => {
  const g = gateway((req) => req.method === 'GET'
    ? { status: 200, body: [wire('user/release/notes', 'd', 'b')] }
    : { status: 200, body: wire('user/release/notes', 'd', 'b2 as stored') })
  const page = createSkillsPage(g.ports)
  await tick()
  page.edit(page.list.get().data![0]!, { description: 'd', body: 'b2' })
  const r = await page.save('user/release/notes')
  expect(r.ok).toBe(true)
  expect(g.requests[1]).toMatchObject({ method: 'PUT', path: '/api/skills/user%2Frelease%2Fnotes', body: { description: 'd', body: 'b2' } })
  expect(Object.keys(g.requests[1]!.body as object).sort()).toEqual(['body', 'description'])
  expect(page.list.get().data![0]!.body).toBe('b2 as stored')
  expect(page.drafts.get().items).toEqual({})
})

it('a refused save keeps the draft; a save with no answer keeps it too and reloads the list', async () => {
  const answer = { status: 400, body: { error: 'invalid skill id' } }
  const g = gateway((req) => (req.method === 'GET' ? { status: 200, body: [wire('user/a', 'd', 'b')] } : answer))
  const page = createSkillsPage(g.ports)
  await tick()
  page.edit(page.list.get().data![0]!, { description: 'd', body: 'mine' })
  expect(await page.save('user/a')).toMatchObject({ ok: false, error: { kind: 'refused', message: 'invalid skill id' } })
  expect(page.drafts.get().items['user/a']).toEqual({ description: 'd', body: 'mine' })

  g.ports.http = (req) => { g.requests.push(req); return req.method === 'GET' ? Promise.resolve({ status: 200, body: [] }) : Promise.reject(new Error('offline')) }
  expect(await page.save('user/a')).toMatchObject({ ok: false, error: { kind: 'unknown' } })
  expect(page.drafts.get().items['user/a']).toEqual({ description: 'd', body: 'mine' })
  expect(g.requests.filter((r) => r.method === 'GET')).toHaveLength(2)
})

it('a new skill that would replace an existing one is refused before anything is sent', async () => {
  const g = gateway(() => ({ status: 200, body: [wire('user/notes', 'd', 'b'), wire('user/release/notes', 'd', 'b')] }))
  const page = createSkillsPage(g.ports)
  await tick()
  page.editNew({ name: 'notes', group: '', description: 'x', body: 'y' })
  expect(await page.create()).toMatchObject({ ok: false, error: { kind: 'refused' } })
  expect(g.requests.map((r) => r.method)).toEqual(['GET'])
  expect(newSkillProblem({ name: 'notes', group: '', description: 'x', body: 'y' }, page.list.get().data!.slice(1))).toBeNull()
  expect(newSkillProblem({ name: 'a b', group: '', description: 'x', body: 'y' }, [])).toMatch(/letters, digits/)
  expect(newSkillProblem({ name: 'ok', group: '', description: ' ', body: 'y' }, [])).toMatch(/Add a name/)
  const both = page.list.get().data!
  expect(newSkillProblem({ name: 'notes', group: 'release', description: 'x', body: 'y' }, both)).toMatch(/in release is already called notes/)
  expect(newSkillProblem({ name: 'notes', group: 'docs', description: 'x', body: 'y' }, both)).toBeNull()
  expect(newSkillProblem({ name: 'n', group: '../x', description: 'x', body: 'y' }, [])).toMatch(/plain name/)
  expect(newSkillProblem({ name: 'n', group: 'a.b', description: 'x', body: 'y' }, [])).toMatch(/plain name/)
})

it('create sends the group and opens the skill in it', async () => {
  let listed: unknown[] = []
  const g = gateway((req) => {
    if (req.method === 'GET') return { status: 200, body: listed }
    listed = [{ id: 'user/release/fresh', description: 'x', group: 'release', body: 'y', updated_at: null }]
    return { status: 201, body: { id: 'fresh', description: 'x', group: 'release', body: 'y', updated_at: null } }
  })
  const page = createSkillsPage(g.ports)
  await tick()
  page.editNew({ name: 'fresh', group: 'release', description: 'x', body: 'y' })
  expect((await page.create()).ok).toBe(true)
  expect(g.requests[1]).toMatchObject({ method: 'POST', path: '/api/skills', body: { id: 'fresh', group: 'release', description: 'x', body: 'y' } })
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'user/release/fresh' })
})

it('create sends the name, description and instructions, then opens the new skill', async () => {
  let listed: unknown[] = []
  const g = gateway((req) => {
    if (req.method === 'GET') return { status: 200, body: listed }
    listed = [{ id: 'user/fresh', description: 'x', group: null, body: 'y', updated_at: null }]
    return { status: 201, body: { id: 'fresh', description: 'x', group: null, body: 'y', updated_at: null } }
  })
  const page = createSkillsPage(g.ports)
  await tick()
  page.selection.choose({ kind: 'new' })
  page.editNew({ name: 'fresh', group: '', description: 'x', body: 'y' })
  expect((await page.create()).ok).toBe(true)
  expect(g.requests[1]).toMatchObject({ method: 'POST', path: '/api/skills', body: { id: 'fresh', description: 'x', body: 'y' } })
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'user/fresh' })
  expect(page.newDrafts.get().items).toEqual({})
})

it('delete sends the full id and the list then shows what Seal still has', async () => {
  let listed = [wire('user/release/notes', 'd', 'b'), wire('user/docs/notes', 'd', 'b'), wire('user/core/x', 'd', 'b')]
  const g = gateway((req) => {
    if (req.method === 'GET') return { status: 200, body: listed }
    listed = listed.filter((s) => s.id !== 'user/release/notes')
    return { status: 204, body: null }
  })
  const page = createSkillsPage(g.ports)
  await tick()
  expect((await page.remove('user/release/notes')).ok).toBe(true)
  expect(g.requests[1]).toMatchObject({ method: 'DELETE', path: '/api/skills/user%2Frelease%2Fnotes' })
  expect(page.list.get().data!.map((s) => s.id)).toEqual(['user/docs/notes', 'user/core/x'])
  expect(await page.remove('user/core/x')).toMatchObject({ ok: false, error: { kind: 'failed' } })
})

it('a skill changed elsewhere while edited keeps the draft and says so; keep mine or take theirs ends it', async () => {
  let body = 'b'
  const g = gateway((req) => (req.method === 'GET'
    ? { status: 200, body: [{ id: 'user/a', description: 'd', group: null, body, updated_at: null }] }
    : { status: 200, body: {} }))
  const page = createSkillsPage(g.ports)
  await tick()
  const now = () => page.list.get().data![0]!
  page.edit(now(), { description: 'd', body: 'mine' })
  expect(page.drift(now())).toBe('none')
  body = 'theirs'
  page.list.refresh()
  await tick()
  expect(now().body).toBe('theirs')
  expect(page.drift(now())).toBe('changed')
  expect(page.drafts.get().items['user/a']).toEqual({ description: 'd', body: 'mine' })
  const refused = await page.save('user/a')
  expect(refused).toMatchObject({ ok: false, error: { kind: 'refused' } })
  expect(g.requests.filter((r) => r.method === 'PUT')).toEqual([])

  page.keepMine(now())
  expect(page.drift(now())).toBe('none')
  expect(page.drafts.get().items['user/a']).toEqual({ description: 'd', body: 'mine' })

  body = 'theirs again'
  page.list.refresh()
  await tick()
  expect(page.drift(now())).toBe('changed')
  page.revert('user/a')
  expect(page.drift(now())).toBe('none')
  expect(page.drafts.get().items).toEqual({})
})

it('an edit typed while its own save runs is not taken for a change elsewhere', async () => {
  let body = 'b'
  const g = gateway((req) => {
    if (req.method === 'PUT') { body = (req.body as { body: string }).body; return { status: 200, body: { id: 'user/a', description: 'd', group: null, body, updated_at: null } } }
    return { status: 200, body: [{ id: 'user/a', description: 'd', group: null, body, updated_at: null }] }
  })
  const page = createSkillsPage(g.ports)
  await tick()
  const now = () => page.list.get().data![0]!
  page.edit(now(), { description: 'd', body: 'one' })
  const saving = page.save('user/a')
  page.edit(now(), { description: 'd', body: 'one two' })
  await saving
  page.list.refresh()
  await tick()
  expect(now().body).toBe('one')
  expect(page.drift(now())).toBe('none')
  expect(page.drafts.get().items['user/a']).toEqual({ description: 'd', body: 'one two' })
})

it('a save names the version its draft started from; a refusal for a stale version keeps the draft and shows the saved skill', async () => {
  let stored = { id: 'user/a', description: 'd', group: null, body: 'b', updated_at: null, version: 'v1' }
  const g = gateway((req) => {
    if (req.method === 'GET') return { status: 200, body: [stored] }
    const sent = req.body as { body: string; if_version?: string }
    if (sent.if_version !== stored.version) return { status: 409, body: { error: 'changed', code: 'stale_version', details: stored } }
    stored = { ...stored, body: sent.body, version: `${stored.version}+` }
    return { status: 200, body: stored }
  })
  const page = createSkillsPage(g.ports)
  await tick()
  const now = () => page.list.get().data![0]!
  page.edit(now(), { description: 'd', body: 'mine' })
  stored = { ...stored, body: 'theirs', version: 'v2' }

  const refused = await page.save('user/a')
  expect(refused).toMatchObject({ ok: false, error: { kind: 'refused', code: 'stale_version' } })
  expect(g.requests[1]!.body).toMatchObject({ body: 'mine', if_version: 'v1' })
  expect(page.drafts.get().items['user/a']).toEqual({ description: 'd', body: 'mine' })
  expect(now()).toMatchObject({ body: 'theirs', version: 'v2' })
  expect(page.drift(now())).toBe('changed')

  page.keepMine(now())
  expect(page.drift(now())).toBe('none')
  expect((await page.save('user/a')).ok).toBe(true)
  expect(g.requests[2]!.body).toMatchObject({ body: 'mine', if_version: 'v2' })
  expect(stored.body).toBe('mine')
  expect(page.drafts.get().items).toEqual({})
})

it('loading the saved skill after a refusal drops the draft and ends the choice', async () => {
  const stored = { id: 'user/a', description: 'd', group: null, body: 'theirs', updated_at: null, version: 'v2' }
  const g = gateway((req) => (req.method === 'GET'
    ? { status: 200, body: [{ ...stored, body: 'b', version: 'v1' }] }
    : { status: 409, body: { error: 'changed', code: 'stale_version', details: stored } }))
  const page = createSkillsPage(g.ports)
  await tick()
  page.edit(page.list.get().data![0]!, { description: 'd', body: 'mine' })
  await page.save('user/a')
  page.revert('user/a')
  expect(page.drafts.get().items).toEqual({})
  expect(page.drift(page.list.get().data![0]!)).toBe('none')
  expect(page.refused.get()).toEqual({})
})

it('a skill kept in a group from before the plain-name rule asks for a new one instead of saving', async () => {
  expect(skillGroupProblem(sk('user/a.b/notes', 'a.b'))).toMatch(/Create it again/)
  expect(skillGroupProblem(sk('user/release/notes', 'release'))).toBeNull()
  expect(skillGroupProblem(sk('user/notes', null))).toBeNull()
  const g = gateway(() => ({ status: 200, body: [{ id: 'user/a.b/notes', description: 'd', group: 'a.b', body: 'b', updated_at: null }] }))
  const page = createSkillsPage(g.ports)
  await tick()
  const skill = page.list.get().data![0]!
  page.edit(skill, { description: 'new', body: 'b' })
  expect(await page.save(skill.id)).toMatchObject({ ok: false, error: { kind: 'refused' } })
  expect(g.requests.map((r) => r.method)).toEqual(['GET'])
})
