import { groupFieldProblem, groupProblem } from './groups'

it('a group is a plain name, as Seal checks it', () => {
  for (const ok of ['', '  ', 'team', 'Team_2', 'a-b', '_x', 'a'.repeat(64), ' core ']) expect(groupProblem(ok)).toBeNull()
  for (const bad of ['-team', 'a.b', '.hidden', 'a/b', 'a\\b', 'two words', 'ü', 'a'.repeat(65)]) expect(groupProblem(bad)).toMatch(/plain name/)
})

it('a group kept from before the rule must be changed before saving', () => {
  expect(groupFieldProblem('a.b', 'a.b')).toMatch(/Change it to save/)
  expect(groupFieldProblem('a.c', 'a.b')).toMatch(/plain name/)
  expect(groupFieldProblem('team', 'a.b')).toBeNull()
  expect(groupFieldProblem('', 'a.b')).toBeNull()
  expect(groupFieldProblem('team', null)).toBeNull()
})
