import type { Skill } from '../api/skills'
import { groupSkills, shortName } from './skills'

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
