import { branchProblem, repoLabel, repoProblem, repoRows, repoWhere, resolveRepo, type RepoFacts, type RepoRow } from './repo'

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

const facts = (over: Partial<RepoFacts> = {}): RepoFacts => ({
  registered: [
    { id: 'seal-harness', url: 'https://github.com/o/seal-harness.git' },
    { id: 'docs', url: 'git@github.com:o/docs.git' },
  ],
  history: ['git://127.0.0.1:9418/e2e-repo', 'https://github.com/o/seal-harness.git', ' '],
  ...over,
})
const shown = (rows: RepoRow[]) => rows.map((r) => `${r.kind}:${r.text}${r.kind === 'registered' ? ` (${r.where})` : ''}`)

it('offers no repository, then the repositories from Settings by name, then the ones used before, each once', () => {
  expect(shown(repoRows(facts(), '', ''))).toEqual([
    'none:No repository',
    'heading:From Settings',
    'registered:seal-harness (github.com/o/seal-harness)',
    'registered:docs (github.com/o/docs)',
    'heading:Used before',
    'history:git://127.0.0.1:9418/e2e-repo',
  ])
})

it('a repository chosen before still lists every other one', () => {
  const current = 'https://github.com/o/seal-harness.git'
  expect(repoLabel(facts(), current)).toBe('seal-harness')
  expect(shown(repoRows(facts(), 'seal-harness', current))).toEqual(shown(repoRows(facts(), '', '')))
  const used = 'git://127.0.0.1:9418/e2e-repo'
  expect(shown(repoRows(facts(), used, used))).toEqual(shown(repoRows(facts(), '', '')))
})

it('typing narrows by name or address, and offers the address as typed last', () => {
  expect(shown(repoRows(facts(), 'DOCS', ''))).toEqual(['none:No repository', 'heading:From Settings', 'registered:docs (github.com/o/docs)'])
  expect(shown(repoRows(facts(), '9418', ''))).toEqual(['none:No repository', 'heading:Used before', 'history:git://127.0.0.1:9418/e2e-repo'])
  expect(shown(repoRows(facts(), 'https://h/other', ''))).toEqual(['none:No repository', 'heading:Use the address as typed', 'typed:https://h/other'])
  // A name or address already listed is not offered twice.
  expect(repoRows(facts(), 'git@github.com:o/docs.git', '').some((r) => r.kind === 'typed')).toBe(false)
})

it('says when the repositories from Settings are still loading or could not be listed', () => {
  expect(shown(repoRows(facts({ registered: [], loading: true }), '', '')).slice(-1)).toEqual(['note:Loading repositories…'])
  expect(shown(repoRows(facts({ registered: [], failed: true }), '', '')).slice(-1)).toEqual(["note:Seal couldn't list the repositories from Settings."])
})

it('a name from Settings stands for its address; anything else is the address itself', () => {
  expect(resolveRepo(facts(), ' docs ')).toBe('git@github.com:o/docs.git')
  expect(resolveRepo(facts(), 'git://h/r ')).toBe('git://h/r')
  expect(resolveRepo(facts(), '')).toBe('')
  expect(repoLabel(facts(), 'git://h/r')).toBe('git://h/r')
  expect(repoLabel(facts(), '')).toBe('')
})

it('says where a repository lives without the scheme, sign-in or .git', () => {
  expect(repoWhere('https://github.com/o/r.git')).toBe('github.com/o/r')
  expect(repoWhere('ssh://git@host:22/o/r/')).toBe('host:22/o/r')
  expect(repoWhere('git@github.com:o/r.git')).toBe('github.com/o/r')
  expect(repoWhere('git://127.0.0.1:9418/e2e-repo')).toBe('127.0.0.1:9418/e2e-repo')
})
