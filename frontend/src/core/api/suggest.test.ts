import { createFakePorts } from '../connection/fakePorts'
import type { Ports } from '../ports'
import { askSuggest, SUGGEST_DEADLINE_MS, type Why } from './suggest'

/** The whole request the fake gateway received, as it would go out. */
function sentBody(f: ReturnType<typeof createFakePorts>): Record<string, unknown> {
  const req = f.requests[0]
  expect(req).toMatchObject({ method: 'POST', path: '/api/sessions/suggest' })
  const body = req?.body
  if (typeof body !== 'object' || body === null) throw new Error('the request carried no body')
  return body as Record<string, unknown>
}

it('reads a full answer: the guess for each field it was given, and the fields it left out', async () => {
  const f = createFakePorts()
  f.answerHttp(() => ({
    status: 200,
    body: {
      suggestions: {
        repo: { value: 'git@h:a/b', probability: 0.82 },
        model: { value: 'ollama::qwen3:8b', probability: 0.61 },
        agent: { value: 'repo--agents-md', probability: 1 },
      },
      skipped: { machine: 'only-one-machine' },
    },
  }))
  expect(await askSuggest(f.ports, { message: 'add a retry to the cron parser', open: ['repo', 'agent', 'model', 'machine'], known: {} })).toEqual({
    ok: true,
    value: {
      suggestions: {
        repo: { value: 'git@h:a/b', probability: 0.82 },
        model: { value: 'ollama::qwen3:8b', probability: 0.61 },
        agent: { value: 'repo--agents-md', probability: 1 },
      },
      skipped: { machine: 'only-one-machine' },
    },
  })
})

it('an empty body means "nothing to suggest", which is not a failure', async () => {
  const empty = createFakePorts()
  empty.answerHttp(() => ({ status: 200, body: {} }))
  expect(await askSuggest(empty.ports, { message: 'a real task description', open: [], known: {} }))
    .toEqual({ ok: true, value: { suggestions: {}, skipped: {} } })
})

it('a null body is not an error either: a failure to propose never reaches the page as one', async () => {
  const f = createFakePorts()
  f.answerHttp(() => ({ status: 200, body: null }))
  expect(await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} }))
    .toEqual({ ok: true, value: { suggestions: {}, skipped: {} } })
})

it('a body that is not an object is read as nothing to suggest, not as a damaged answer', async () => {
  for (const body of ['hi', [], 7, true]) {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body }))
    expect(await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} }))
      .toEqual({ ok: true, value: { suggestions: {}, skipped: {} } })
  }
})

it('one malformed guess discards the whole answer, so no half-read answer is ever applied', async () => {
  const cases: unknown[] = [
    // a probability as a string: the wire says a number, and guessing what was meant is worse than nothing
    { suggestions: { repo: { value: 'x', probability: '0.9' } } },
    // out of range on both sides
    { suggestions: { repo: { value: 'x', probability: 1.5 } } },
    { suggestions: { repo: { value: 'x', probability: -0.1 } } },
    // not a finite number
    { suggestions: { repo: { value: 'x', probability: Number.NaN } } },
    // an empty value names nothing
    { suggestions: { repo: { value: '', probability: 0.9 } } },
    { suggestions: { repo: { value: 42, probability: 0.9 } } },
    // a guess that is not an object at all
    { suggestions: { repo: 'git@h:a/b' } },
    // and one bad field takes the good ones with it
    { suggestions: { repo: { value: 'x', probability: 0.9 }, agent: { value: 'a', probability: 2 } } },
  ]
  for (const body of cases) {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body }))
    expect(await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} }))
      .toMatchObject({ ok: false, error: { kind: 'failed' } })
  }
})

it('every reason Seal can give for proposing nothing survives the round trip', async () => {
  const reasons: readonly Why[] = [
    'not-configured', 'message-too-long', 'no-open-fields', 'unreadable',
    'no-usable-provider', 'bad-open', 'model-unreachable', 'model-refused',
  ]
  for (const why of reasons) {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: { suggestions: {}, skipped: {}, why } }))
    expect(await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} }))
      .toEqual({ ok: true, value: { suggestions: {}, skipped: {}, why } })
  }
})

it('a reason this client does not know is dropped, not fatal: the answer still stands', async () => {
  const f = createFakePorts()
  f.answerHttp(() => ({ status: 200, body: { suggestions: {}, skipped: {}, why: 'from-a-newer-server' } }))
  const answer = await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} })
  expect(answer).toEqual({ ok: true, value: { suggestions: {}, skipped: {} } })
  if (answer.ok) expect(answer.value.why).toBeUndefined()
})

it('a skip reason string this client does not know is dropped, not fatal — a newer vocabulary is not a malformed field', async () => {
  const f = createFakePorts()
  f.answerHttp(() => ({
    status: 200,
    body: { suggestions: {}, skipped: { machine: 'only-one-machine', repo: 'from-a-newer-server' } },
  }))
  expect(await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} }))
    .toEqual({ ok: true, value: { suggestions: {}, skipped: { machine: 'only-one-machine' } } })
})

it('a skip reason that is not a string is a malformed field and discards the whole answer', async () => {
  for (const body of [
    { suggestions: {}, skipped: { agent: 7 } },
    { suggestions: {}, skipped: { agent: null } },
    { suggestions: {}, skipped: { agent: { reason: 'no-control' } } },
    // the shape being right does not excuse a wrong-typed sibling
    { suggestions: { repo: { value: 'x', probability: 0.9 } }, skipped: { agent: 7 } },
  ]) {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body }))
    expect(await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} }))
      .toMatchObject({ ok: false, error: { kind: 'failed' } })
  }
})

it('a field this client cannot guess is dropped from both maps, without costing the fields it knows', async () => {
  const f = createFakePorts()
  f.answerHttp(() => ({
    status: 200,
    body: {
      // A newer server may learn to guess a fifth field. Its guess and its reason
      // must both be dropped, not fail the answer and not reach the page.
      suggestions: { repo: { value: 'git@h:a/b', probability: 0.9 }, branch: { value: 'main', probability: 0.9 } },
      skipped: { model: 'below-threshold', attachment: 'no-control' },
    },
  }))
  expect(await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} })).toEqual({
    ok: true,
    value: {
      suggestions: { repo: { value: 'git@h:a/b', probability: 0.9 } },
      skipped: { model: 'below-threshold' },
    },
  })
})

it('a suggestions or skipped that is not an object is a malformed field and discards the whole answer', async () => {
  for (const body of [
    { suggestions: [], skipped: {} },
    { suggestions: 'x', skipped: {} },
    { suggestions: {}, skipped: [] },
    { suggestions: {}, skipped: 7 },
  ]) {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body }))
    expect(await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} }))
      .toMatchObject({ ok: false, error: { kind: 'failed' } })
  }
})

it('a why that is not a string is a malformed field and discards the whole answer', async () => {
  for (const why of [7, null, true, ['not-configured'], { why: 'not-configured' }]) {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: { suggestions: {}, skipped: {}, why } }))
    // `null` is "absent" by the JSON conventions this codec already uses, so only a
    // non-null non-string is malformed.
    const answer = await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} })
    if (why === null) expect(answer).toEqual({ ok: true, value: { suggestions: {}, skipped: {} } })
    else expect(answer).toMatchObject({ ok: false, error: { kind: 'failed' } })
  }
})

it('sends exactly the message, the open fields and the known repository — and no repository key when there is none', async () => {
  const message = 'add a retry to the cron parser\nand cover it with tests'

  const withRepo = createFakePorts()
  withRepo.answerHttp(() => ({ status: 200, body: {} }))
  await askSuggest(withRepo.ports, { message, open: ['model', 'repo'], known: { repo: 'git@h:a/b' } })
  const known = sentBody(withRepo)
  expect(Object.keys(known).sort()).toEqual(['known', 'message', 'open'])
  expect(known['message']).toBe(message)
  expect(known['open']).toEqual(['model', 'repo'])
  expect(known['known']).toEqual({ repo: 'git@h:a/b' })

  const noRepo = createFakePorts()
  noRepo.answerHttp(() => ({ status: 200, body: {} }))
  await askSuggest(noRepo.ports, { message, open: ['repo'], known: {} })
  expect(sentBody(noRepo)['known']).toEqual({})
  // Not `repo: undefined` serialised, and not an empty string: the key is absent.
  expect(Object.keys(sentBody(noRepo)['known'] as object)).toEqual([])

  const blankRepo = createFakePorts()
  blankRepo.answerHttp(() => ({ status: 200, body: {} }))
  await askSuggest(blankRepo.ports, { message, open: [], known: { repo: '  ' } })
  expect(sentBody(blankRepo)['known']).toEqual({})
})

it('waits past the server own 5 s decision deadline, so a slow model answers instead of the client giving up', async () => {
  const deadlines: number[] = []
  const ports = {
    clock: { now: () => 0, setTimer: (ms: number) => (deadlines.push(ms), () => {}) },
    http: async () => ({ status: 200, body: null }),
  } as unknown as Ports
  await askSuggest(ports, { message: 'a real task description', open: [], known: {} })
  expect(deadlines).toEqual([SUGGEST_DEADLINE_MS])
  expect(SUGGEST_DEADLINE_MS).toBeGreaterThan(5_000)
})

it('a gateway failure is still a failure, so a real outage is not mistaken for "nothing to suggest"', async () => {
  const f = createFakePorts()
  f.answerHttp(() => ({ status: 500, body: { error: 'boom' } }))
  expect(await askSuggest(f.ports, { message: 'a real task description', open: [], known: {} }))
    .toMatchObject({ ok: false, error: { kind: 'failed' } })
})

it('an abort from the caller reaches the request the gateway actually sees', async () => {
  const f = createFakePorts()
  f.answerHttp((req) => new Promise((_, reject) => req.signal?.addEventListener('abort', () => reject(new Error('aborted')))))
  const ask = new AbortController()
  const pending = askSuggest(f.ports, { message: 'a real task description', open: [], known: {} }, ask.signal)
  ask.abort()
  expect(await pending).toMatchObject({ ok: false, error: { kind: 'unknown' } })
  expect(f.requests[0]?.signal?.aborted).toBe(true)
})
