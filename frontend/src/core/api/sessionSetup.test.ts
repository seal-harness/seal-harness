import type { HttpRequest, Ports } from '../ports'
import { getRepoHistory, setupRepo, SETUP_REPO_DEADLINE_MS } from './sessionSetup'

function portsAnswering(status: number, body: unknown) {
  const reqs: HttpRequest[] = []
  const deadlines: number[] = []
  const ports = {
    clock: { now: () => 0, setTimer: (ms: number) => (deadlines.push(ms), () => {}) },
    http: async (req: HttpRequest) => (reqs.push(req), { status, body }),
  } as unknown as Ports
  return { ports, reqs, deadlines }
}

it('asks Seal to clone with a two-minute deadline, leaving out a blank branch', async () => {
  const p = portsAnswering(200, { ok: true, message: 'Cloned' })
  expect(await setupRepo(p.ports, 's 1', ' git://h/r ', '  ')).toEqual({ ok: true, value: { message: 'Cloned' } })
  await setupRepo(p.ports, 's1', 'git://h/r', ' dev ')
  expect(p.reqs.map((r) => [r.method, r.path, r.body])).toEqual([
    ['POST', '/api/sessions/s%201/setup-repo', { url: 'git://h/r' }],
    ['POST', '/api/sessions/s1/setup-repo', { url: 'git://h/r', branch: 'dev' }],
  ])
  expect(p.deadlines).toEqual([SETUP_REPO_DEADLINE_MS, SETUP_REPO_DEADLINE_MS])
  expect(SETUP_REPO_DEADLINE_MS).toBe(120_000)
})

it("passes on Seal's reason when the clone fails", async () => {
  const p = portsAnswering(400, { error: 'SETUP_REPO: invalid url: url is empty' })
  expect(await setupRepo(p.ports, 's1', 'x')).toMatchObject({ ok: false, error: { kind: 'refused', message: 'SETUP_REPO: invalid url: url is empty' } })
})

it('reads the addresses used before', async () => {
  expect(await getRepoHistory(portsAnswering(200, { last_options: null, custom_models: [], repo_history: ['git@h:a/b'] }).ports)).toEqual({ ok: true, value: ['git@h:a/b'] })
  expect(await getRepoHistory(portsAnswering(200, { last_options: null }).ports)).toEqual({ ok: true, value: [] })
})
