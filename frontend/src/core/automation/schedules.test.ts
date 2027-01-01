import { schedule as scheduleDecoder, type Schedule } from '../api/schedules'

const scheduleDecoderFrom = () => scheduleDecoder
import { createFakePorts } from '../connection/fakePorts'
import type { Ports } from '../ports'
import { agentChoices, createSchedulesPage, fieldProblems, fieldsOf, modelChoices, providerChoices, scheduleState, scheduleWords } from './schedules'

const tick = () => new Promise((done) => setTimeout(done))

const wire = (id: string, extra: Record<string, unknown> = {}) => ({
  id, name: id, schedule: '0 3 * * *', timezone: null, prompt: 'Check things', agent_def_id: null, provider: null, model: null,
  enabled: true, one_shot: false, created_at: 't', updated_at: 't', last_fire: null, run_count: 0, consecutive_failures: 0, ...extra,
})

const sched = (over: Partial<Schedule>): Schedule => ({
  id: 'a', name: 'a', schedule: '0 3 * * *', timezone: null, kind: 'message', message: 'm', program: '', args: '',
  workdir: null, messageAfter: false, agentId: null, provider: null, model: null, enabled: true, oneShot: false,
  lastRun: null, runs: 0, failuresInARow: 0, latestRun: null, ...over,
})

it('opening the page reads the list once and writes nothing', async () => {
  const fake = createFakePorts()
  const writes: string[] = []
  fake.ports.tabStore.set = (k) => { writes.push(k) }
  fake.ports.http = (req) => { fake.requests.push(req); return Promise.resolve({ status: 200, body: [wire('nightly', { timezone: 'Europe/Berlin', consecutive_failures: 2 })] }) }
  const page = createSchedulesPage(fake.ports)
  await tick()
  expect(fake.requests.map((r) => `${r.method} ${r.path}`)).toEqual(['GET /api/cron', 'GET /api/agents', 'GET /api/providers/all'])
  expect(page.list.get().data).toEqual([sched({ id: 'nightly', name: 'nightly', timezone: 'Europe/Berlin', message: 'Check things', failuresInARow: 2 })])
  expect(writes).toEqual([])
})

it('failures in a row show whether the schedule is on or off', () => {
  expect(scheduleState(sched({ failuresInARow: 2 }))).toEqual({ kind: 'failing', failures: 2, enabled: true })
  expect(scheduleState(sched({ enabled: false, failuresInARow: 5 }))).toEqual({ kind: 'failing', failures: 5, enabled: false })
  expect(scheduleState(sched({ enabled: false }))).toEqual({ kind: 'off' })
  expect(scheduleState(sched({}))).toEqual({ kind: 'on' })
})

it('shows uncommon schedule text as written', () => {
  expect(scheduleWords({ schedule: '0 3 * * *', kind: 'message' })).toBe('Every day at 03:00')
  expect(scheduleWords({ schedule: '0 3 1-7 * 1', kind: 'message' })).toBe('0 3 1-7 * 1')
})

/** Fake ports whose gateway answers with `reply`, recording requests. */
function gateway(reply: (req: Parameters<Ports['http']>[0]) => { status: number; body: unknown }) {
  const fake = createFakePorts()
  fake.ports.http = (req) => { fake.requests.push(req); return Promise.resolve(reply(req)) }
  return fake
}

const listOrAgents = (req: Parameters<Ports['http']>[0], schedules: unknown[]) =>
  req.path === '/api/agents' || req.path === '/api/providers/all' ? { status: 200, body: [] } : { status: 200, body: schedules }

it('save sends only what changed, then shows the schedule as stored and drops the draft', async () => {
  const g = gateway((req) => req.method === 'GET'
    ? listOrAgents(req, [wire('n1', { timezone: 'Europe/Berlin' })])
    : { status: 200, body: wire('n1', { timezone: 'Europe/Berlin', schedule: '0 4 * * *', next_fire: '2026-12-01T03:00:00Z' }) })
  const page = createSchedulesPage(g.ports)
  await tick()
  const s = page.list.get().data![0]!
  page.edit(s, { ...fieldsOf(s), schedule: '0 4 * * *' })
  expect((await page.save('n1')).ok).toBe(true)
  const put = g.requests.find((r) => r.method === 'PUT')
  expect(put).toMatchObject({ path: '/api/cron/n1', body: { schedule: '0 4 * * *' } })
  expect(Object.keys(put!.body as object)).toEqual(['schedule'])
  expect(page.list.get().data![0]).toMatchObject({ schedule: '0 4 * * *', nextRun: '2026-12-01T03:00:00Z' })
  expect(page.drafts.get().items).toEqual({})
})

it('an edit back to the saved values leaves no draft', async () => {
  const page = createSchedulesPage(gateway((req) => listOrAgents(req, [])).ports)
  const s = sched({})
  page.edit(s, { ...fieldsOf(s), name: 'b' })
  expect(page.drafts.get().items).toEqual({ a: { ...fieldsOf(s), name: 'b' } })
  page.edit(s, fieldsOf(s))
  expect(page.drafts.get().items).toEqual({})
})

it('nothing is sent while a field has a problem; a refused save keeps the draft', async () => {
  const g = gateway((req) => req.method === 'GET' ? listOrAgents(req, [wire('n1')]) : { status: 400, body: { error: 'timezone not found in tz database: Mars/Base' } })
  const page = createSchedulesPage(g.ports)
  await tick()
  const s = page.list.get().data![0]!
  page.edit(s, { ...fieldsOf(s), schedule: '0 25 * * *' })
  expect(await page.save('n1')).toMatchObject({ ok: false, error: { kind: 'refused', message: expect.stringMatching(/^Hour must be/) } })
  expect(g.requests.filter((r) => r.method === 'PUT')).toHaveLength(0)
  page.edit(s, { ...fieldsOf(s), timezone: 'Mars/Base' })
  expect(await page.save('n1')).toMatchObject({ ok: false, error: { kind: 'refused', message: 'timezone not found in tz database: Mars/Base' } })
  expect(page.drafts.get().items.n1).toMatchObject({ timezone: 'Mars/Base' })
})

it('checks the name and the message as the gateway does', () => {
  const f = fieldsOf(sched({}))
  expect(fieldProblems(f)).toEqual({})
  expect(fieldProblems({ ...f, name: ' ', message: '' })).toEqual({ name: 'Add a name.', message: 'Add a message.' })
  expect(fieldProblems({ ...f, name: 'x'.repeat(101) }).name).toMatch(/This has 101/)
  expect(fieldProblems({ ...f, name: '\u{1F600}'.repeat(100) }).name).toBeUndefined()
  expect(fieldProblems({ ...f, message: '  /queue resume' }).message).toMatch(/can't start with \//)
  expect(fieldProblems({ ...f, message: 'x'.repeat(4001) }).message).toMatch(/This has 4,001/)
})

it('switching on or off sends only that and keeps unsaved edits as a draft', async () => {
  const g = gateway((req) => req.method === 'GET' ? listOrAgents(req, [wire('n1', { enabled: false })]) : { status: 200, body: wire('n1', { enabled: true }) })
  const page = createSchedulesPage(g.ports)
  await tick()
  const s = page.list.get().data![0]!
  page.edit(s, { ...fieldsOf(s), name: 'renamed' })
  expect((await page.setEnabled('n1', true)).ok).toBe(true)
  expect(g.requests.find((r) => r.method === 'PUT')).toMatchObject({ path: '/api/cron/n1', body: { enabled: true } })
  expect(Object.keys(g.requests.find((r) => r.method === 'PUT')!.body as object)).toEqual(['enabled'])
  expect(page.list.get().data![0]!.enabled).toBe(true)
  expect(page.drafts.get().items.n1).toMatchObject({ name: 'renamed' })
})

it('create sends the form, leaving out an empty time zone and agent, then opens the new schedule', async () => {
  const g = gateway((req) => req.method === 'GET' ? listOrAgents(req, []) : { status: 201, body: wire('fresh-1', { name: 'fresh', enabled: true }) })
  const page = createSchedulesPage(g.ports)
  await tick()
  page.selection.choose({ kind: 'new' })
  page.editNew({ ...page.newForm(), name: ' fresh ', schedule: '0 3 * * *', timezone: '', agentId: '', provider: '', model: '', message: 'Check things', enabled: true, oneShot: false })
  expect((await page.create()).ok).toBe(true)
  expect(g.requests.find((r) => r.method === 'POST')).toMatchObject({ path: '/api/cron', body: { name: 'fresh', schedule: '0 3 * * *', prompt: 'Check things', enabled: true } })
  expect(Object.keys(g.requests.find((r) => r.method === 'POST')!.body as object).sort()).toEqual(['args', 'enabled', 'kind', 'message_after', 'name', 'program', 'prompt', 'schedule'])
  expect(page.selection.get()).toEqual({ kind: 'item', id: 'fresh-1' })
  expect(page.list.get().data!.map((s) => s.id)).toEqual(['fresh-1'])
  expect(page.newDrafts.get().items).toEqual({})
})

it('a new schedule with a problem is not sent, and a create with no answer keeps the form', async () => {
  const g = gateway((req) => req.method === 'GET' ? listOrAgents(req, []) : { status: 201, body: wire('x') })
  const page = createSchedulesPage(g.ports)
  await tick()
  page.editNew({ ...page.newForm(), name: 'n', schedule: '0 3 * * *', timezone: 'Europe/Berlin', agentId: '', provider: '', model: '', message: '/compact', enabled: false, oneShot: false })
  expect(await page.create()).toMatchObject({ ok: false, error: { kind: 'refused' } })
  expect(g.requests.filter((r) => r.method === 'POST')).toHaveLength(0)
  page.editNew({ ...page.newForm(), message: 'fine' })
  g.ports.http = (req) => { g.requests.push(req); return req.method === 'GET' ? Promise.resolve(listOrAgents(req, [])) : Promise.reject(new Error('offline')) }
  expect(await page.create()).toMatchObject({ ok: false, error: { kind: 'unknown' } })
  expect(page.newForm()).toMatchObject({ message: 'fine', timezone: 'Europe/Berlin' })
})

it('delete removes only that schedule once Seal confirms; a failed delete keeps it listed', async () => {
  let listed = [wire('a1'), wire('b1')]
  let answer = { status: 500, body: { error: 'disk full' } as unknown }
  const g = gateway((req) => {
    if (req.method === 'GET') return listOrAgents(req, listed)
    if (answer.status === 204) listed = listed.filter((s) => `/api/cron/${s.id}` !== req.path)
    return answer
  })
  const page = createSchedulesPage(g.ports)
  await tick()
  page.edit(page.list.get().data![0]!, { ...fieldsOf(page.list.get().data![0]!), name: 'draft' })
  expect(await page.remove('a1')).toMatchObject({ ok: false, error: { kind: 'failed', message: 'disk full' } })
  expect(page.list.get().data!.map((s) => s.id)).toEqual(['a1', 'b1'])
  answer = { status: 204, body: null }
  expect((await page.remove('a1')).ok).toBe(true)
  expect(g.requests.filter((r) => r.method === 'DELETE').map((r) => r.path)).toEqual(['/api/cron/a1', '/api/cron/a1'])
  expect(page.list.get().data!.map((s) => s.id)).toEqual(['b1'])
  expect(page.drafts.get().items).toEqual({})
})

it('a save names the version its draft started from; a refusal for a change since keeps the draft until a version is chosen', async () => {
  let stored = { ...wire('n1'), version: 'v1' }
  const g = gateway((req) => {
    if (req.method === 'GET') return listOrAgents(req, [stored])
    const sent = req.body as { name?: string; if_version?: string }
    if (sent.if_version !== stored.version) return { status: 409, body: { error: 'changed', code: 'stale_version', details: stored } }
    stored = { ...stored, ...(sent.name ? { name: sent.name } : {}), version: 'v3' }
    return { status: 200, body: stored }
  })
  const page = createSchedulesPage(g.ports)
  await tick()
  const now = () => page.list.get().data![0]!
  page.edit(now(), { ...fieldsOf(now()), name: 'mine' })
  stored = { ...stored, enabled: false, version: 'v2' }

  expect(await page.save('n1')).toMatchObject({ ok: false, error: { code: 'stale_version' } })
  expect(g.requests.find((r) => r.method === 'PUT')!.body).toEqual({ name: 'mine', if_version: 'v1' })
  expect(page.conflicted('n1')).toBe(true)
  expect(now()).toMatchObject({ enabled: false, version: 'v2' })
  expect(page.drafts.get().items.n1).toMatchObject({ name: 'mine' })
  expect(await page.save('n1')).toMatchObject({ ok: false, error: { kind: 'refused' } })
  expect(g.requests.filter((r) => r.method === 'PUT')).toHaveLength(1)

  page.keepMine(now())
  expect(page.conflicted('n1')).toBe(false)
  expect((await page.save('n1')).ok).toBe(true)
  expect(g.requests.filter((r) => r.method === 'PUT')[1]!.body).toEqual({ name: 'mine', if_version: 'v2' })
  expect(stored.name).toBe('mine')
})

it("switching on or off from this tab doesn't make its own draft stale", async () => {
  let stored = { ...wire('n1', { enabled: false }), version: 'v1' }
  const g = gateway((req) => {
    if (req.method === 'GET') return listOrAgents(req, [stored])
    const sent = req.body as { name?: string; enabled?: boolean; if_version?: string }
    if (sent.if_version !== undefined && sent.if_version !== stored.version) return { status: 409, body: { error: 'changed', code: 'stale_version', details: stored } }
    stored = { ...stored, ...(sent.name ? { name: sent.name } : {}), ...(sent.enabled !== undefined ? { enabled: sent.enabled } : {}), version: `${stored.version}+` }
    return { status: 200, body: stored }
  })
  const page = createSchedulesPage(g.ports)
  await tick()
  page.edit(page.list.get().data![0]!, { ...fieldsOf(page.list.get().data![0]!), name: 'renamed' })
  expect((await page.setEnabled('n1', true)).ok).toBe(true)
  expect((await page.save('n1')).ok).toBe(true)
  expect(stored).toMatchObject({ name: 'renamed', enabled: true })
})

it('provider, model and run-once are read, sent only when changed, and an emptied provider or model is cleared', async () => {
  const g = gateway((req) => req.method === 'GET'
    ? listOrAgents(req, [wire('n1', { provider: 'ollama', model: 'llama3', one_shot: false })])
    : { status: 200, body: wire('n1', { one_shot: true }) })
  const page = createSchedulesPage(g.ports)
  await tick()
  const s = page.list.get().data![0]!
  expect(s).toMatchObject({ provider: 'ollama', model: 'llama3', oneShot: false })
  page.edit(s, { ...fieldsOf(s), provider: '', model: '', oneShot: true })
  expect((await page.save('n1')).ok).toBe(true)
  expect(g.requests.find((r) => r.method === 'PUT')?.body).toEqual({ provider: '', model: '', one_shot: true })
})

it('create sends provider, model and run-once when chosen', async () => {
  const g = gateway((req) => req.method === 'GET' ? listOrAgents(req, []) : { status: 200, body: wire('n1') })
  const page = createSchedulesPage(g.ports)
  await tick()
  page.editNew({ ...page.newForm(), name: 'n1', schedule: '0 3 * * *', timezone: '', agentId: '', provider: 'openai', model: ' gpt-x ', message: 'hi', enabled: false, oneShot: true })
  expect((await page.create()).ok).toBe(true)
  expect(g.requests.find((r) => r.method === 'POST')?.body).toMatchObject({ provider: 'openai', model: 'gpt-x', one_shot: true })
})

const agent = (id: string, group: string | null, extra: Record<string, unknown> = {}) =>
  ({ id, displayName: null, provider: null, model: null, instructions: null, tools: 'all' as const, group, isDefault: false, ...extra })

it('agents are grouped, ungrouped first, and a stored agent that is gone is marked missing once loaded', () => {
  const agents = [agent('b', 'work'), agent('a', null, { displayName: 'Helper', isDefault: true }), agent('c', 'home')]
  expect(agentChoices(agents, '')).toEqual([
    { label: null, choices: [{ value: 'a', text: 'Helper (default)' }] },
    { label: 'home', choices: [{ value: 'c', text: 'c' }] },
    { label: 'work', choices: [{ value: 'b', text: 'b' }] },
  ])
  expect(agentChoices(agents, 'old')[0]).toEqual({ label: null, choices: [{ value: 'old', text: 'old (missing)' }] })
  expect(agentChoices(undefined, 'old')).toEqual([{ label: null, choices: [{ value: 'old', text: 'old' }] }])
})

const prov = (name: string, extra: Record<string, unknown> = {}) => ({
  name, type: name, isDefault: false, defaultModel: null, models: [], baseUrl: null, auth: 'api-key' as const, requiresBaseUrl: false,
  requiresName: false, readiness: null, readinessModels: null, listedModels: [], listedAt: null, ...extra,
})

it('only set-up providers are offered; a stored one that is not is kept and marked missing; models are suggested per provider', () => {
  const all = [prov('anthropic', { auth: 'none' }), prov('openai', { defaultModel: 'm1', models: ['m2', 'm1'], listedModels: ['m3'] })]
  expect(providerChoices(all, '').map((c) => c.value)).toEqual(['openai'])
  expect(providerChoices(all, 'anthropic')[0]).toEqual({ value: 'anthropic', text: 'anthropic (missing)' })
  expect(modelChoices(all, 'openai')).toEqual(['m1', 'm2', 'm3'])
  expect(modelChoices(all, '')).toEqual([])
})

// ---------------------------------------------------------------------------
// WU-7: program schedules in the core
// ---------------------------------------------------------------------------

it('a program schedule is read from the wire, and a job without kind reads as a message one', () => {
  const decoder = scheduleDecoderFrom()
  const program = decoder(wire('p1', {
    kind: 'program', program: '/usr/local/bin/check-mail', args: '--quiet -n 5',
    workdir: '~/work', message_after: true, prompt: '',
  }))
  expect(program).toMatchObject({
    kind: 'program', program: '/usr/local/bin/check-mail', args: '--quiet -n 5',
    workdir: '~/work', messageAfter: true, message: '',
  })
  // Absent kind: every job file written before the two kinds existed.
  expect(decoder(wire('m1')).kind).toBe('message')
  expect(decoder(wire('m1')).program).toBe('')
})

it('latestRun is read from last_run and is null when the job never ran', () => {
  const decoder = scheduleDecoderFrom()
  expect(decoder(wire('m1')).latestRun).toBeNull()
  const ran = decoder(wire('p1', {
    kind: 'program', program: '/bin/true',
    last_run: { status: 'completed', error: null, output: 'hi', output_chars: 2, ended_at: '2026-12-31T09:00:00Z' },
  }))
  expect(ran.latestRun).toEqual({ status: 'completed', error: null, output: 'hi', outputChars: 2, endedAt: '2026-12-31T09:00:00Z' })
})

it('a kind-only edit is a draft and is sent as `kind`', async () => {
  const g = gateway((req) => req.method === 'GET'
    ? listOrAgents(req, [wire('n1')])
    : { status: 200, body: wire('n1', { kind: 'program', program: '/usr/local/bin/check-mail' }) })
  const page = createSchedulesPage(g.ports)
  await tick()
  const s = page.list.get().data![0]!
  page.edit(s, { ...fieldsOf(s), kind: 'program', program: '/usr/local/bin/check-mail' })
  expect(page.drafts.get().items.n1).toBeDefined()
  expect((await page.save('n1')).ok).toBe(true)
  expect(g.requests.find((r) => r.method === 'PUT')?.body).toEqual({ kind: 'program', program: '/usr/local/bin/check-mail' })
})

it('fieldProblems is kind-aware: program, arguments, workdir and the optional message', () => {
  const base = fieldsOf(sched({ kind: 'program', program: '/usr/local/bin/check-mail', message: '' }))
  expect(fieldProblems(base)).toEqual({})
  expect(fieldProblems({ ...base, program: '  ' })).toEqual({ program: 'Add a program to run.' })
  expect(fieldProblems({ ...base, program: 'x'.repeat(256) }).program).toMatch(/Up to 255 characters/)
  expect(fieldProblems({ ...base, program: '~/.seal/keys/x' }).program).toBe("A program can't be in Seal's own folder (~/.seal).")
  expect(fieldProblems({ ...base, program: 'a/b' }).program).toBe('Use a name, an absolute path, or one starting with ~/.')
  expect(fieldProblems({ ...base, program: 'check-mail' }).program).toBeUndefined()
  expect(fieldProblems({ ...base, program: '~/bin/x' }).program).toBeUndefined()
  expect(fieldProblems({ ...base, program: '/usr/bin/x' }).program).toBeUndefined()
  expect(fieldProblems({ ...base, args: 'x'.repeat(1001) }).args).toMatch(/Up to 1,000 characters/)
  expect(fieldProblems({ ...base, workdir: 'rel/dir' }).workdir).toBe('Use an absolute path or one starting with ~/.')
  expect(fieldProblems({ ...base, workdir: '~/.seal/keys' }).workdir).toBe("Seal's own folder can't be used.")
  expect(fieldProblems({ ...base, workdir: '~/work' }).workdir).toBeUndefined()
  // A program schedule's message is optional — no message problem when empty.
  expect(fieldProblems({ ...base, message: '' }).message).toBeUndefined()
  // But the message rules still apply when one is typed.
  expect(fieldProblems({ ...base, message: '/compact' }).message).toMatch(/can't start with \//)
  expect(fieldProblems({ ...base, message: 'x'.repeat(4001) }).message).toMatch(/This has 4,001/)
})

it('scheduleWords appends runs a program for a program schedule', () => {
  expect(scheduleWords({ schedule: '0 3 * * *', kind: 'message' })).toBe('Every day at 03:00')
  expect(scheduleWords({ schedule: '0 3 * * *', kind: 'program' })).toBe('Every day at 03:00 · runs a program')
  expect(scheduleWords({ schedule: '0 3 1-7 * 1', kind: 'program' })).toBe('0 3 1-7 * 1 · runs a program')
})

it('create sends the program fields for a program schedule, and leaves an empty workdir out', async () => {
  const g = gateway((req) => req.method === 'GET' ? listOrAgents(req, []) : { status: 201, body: wire('p1', { kind: 'program' }) })
  const page = createSchedulesPage(g.ports)
  await tick()
  page.editNew({
    name: 'check-mail', schedule: '0 3 * * *', timezone: '', kind: 'program',
    program: ' /usr/local/bin/check-mail ', args: '--quiet', workdir: ' ~/work ',
    messageAfter: true, agentId: '', provider: '', model: '', message: '', enabled: true, oneShot: false,
  })
  expect((await page.create()).ok).toBe(true)
  expect(g.requests.find((r) => r.method === 'POST')?.body).toMatchObject({
    kind: 'program', program: '/usr/local/bin/check-mail', args: '--quiet',
    workdir: '~/work', message_after: true, prompt: '',
  })
})

it('a new program schedule with no program is refused client-side', async () => {
  const g = gateway((req) => req.method === 'GET' ? listOrAgents(req, []) : { status: 201, body: wire('p1') })
  const page = createSchedulesPage(g.ports)
  await tick()
  page.editNew({
    name: 'n', schedule: '0 3 * * *', timezone: '', kind: 'program',
    program: '', args: '', workdir: '', messageAfter: false,
    agentId: '', provider: '', model: '', message: '', enabled: false, oneShot: false,
  })
  expect(await page.create()).toMatchObject({ ok: false, error: { kind: 'refused', message: 'Add a program to run.' } })
  expect(g.requests.filter((r) => r.method === 'POST')).toHaveLength(0)
})
