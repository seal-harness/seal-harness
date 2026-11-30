import type { Skill } from '../api/skills'
import { createFakePorts } from '../connection/fakePorts'
import type { Ports } from '../ports'
import { createSkillsPage, groupSkills, shortName } from './skills'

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
