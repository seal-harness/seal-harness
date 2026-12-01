import { branchProblem, repoProblem, repoSuggestions } from './repo'

it('takes the addresses Seal clones from', () => {
  for (const url of [
    'https://github.com/o/r.git',
    'http://host/r',
    'git://127.0.0.1:9418/repo',
    'ssh://git@host/o/r',
    'git@github.com:o/r.git',
    '  https://github.com/o/r  ',
  ]) expect(repoProblem(url)).toBeNull()
})

it('refuses an address Seal would refuse', () => {
  expect(repoProblem('')).toMatch(/Enter/)
  expect(repoProblem('file:///tmp/repo')).toMatch(/must start with/)
  expect(repoProblem('/tmp/repo')).toMatch(/must start with/)
  expect(repoProblem('github.com/o/r')).toMatch(/must start with/)
  expect(repoProblem(':host:path')).toMatch(/must start with/)
  expect(repoProblem('/a@b:c')).toMatch(/must start with/)
  expect(repoProblem('https://h/r;rm -rf')).toMatch(/can't contain ;/)
  expect(repoProblem('https://h/$(x)')).toMatch(/can't contain \$/)
  expect(repoProblem('https://h/r#frag')).toMatch(/can't contain #/)
  expect(repoProblem('https://h/~u/r')).toMatch(/can't contain ~/)
  expect(repoProblem('https://h/r\nx')).toMatch(/line break/)
})

it('takes a blank branch as the default one and refuses what git refuses', () => {
  expect(branchProblem('')).toBeNull()
  expect(branchProblem('  ')).toBeNull()
  for (const b of ['main', 'feature/x', 'v1.2', 'release-1']) expect(branchProblem(b)).toBeNull()
  for (const b of ['HEAD', '-x', 'a b', 'a~1', 'a^', 'a:b', 'a?', 'a*', 'a[', 'a\\b', 'a\tb', 'a..b', 'a@{1}', '/a', 'a/', 'a//b', 'a.', 'a.lock']) {
    expect(branchProblem(b)).not.toBeNull()
  }
})

it('suggests the repositories set up in Settings first, then the ones used before, each once', () => {
  expect(repoSuggestions(['https://github.com/o/a', 'https://github.com/o/b'], ['git@h:x/y', 'https://github.com/o/a', ' '])).toEqual([
    'https://github.com/o/a', 'https://github.com/o/b', 'git@h:x/y',
  ])
})
