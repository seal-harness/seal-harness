import { problemOf } from './problem'

it('names the known refusals in its own words', () => {
  expect(problemOf({ kind: 'refused', status: 403, message: 'file explorer disabled in config' }).kind).toBe('off')
  expect(problemOf({ kind: 'refused', status: 403, message: 'blocked_path' })).toEqual({ kind: 'blocked', text: "Seal doesn't show this location." })
  expect(problemOf({ kind: 'refused', status: 403, message: 'Permission denied: /root' })).toEqual({ kind: 'denied', text: "Seal isn't allowed to read this location." })
  expect(problemOf({ kind: 'refused', status: 404, message: 'no such file /home/u/x' })).toEqual({ kind: 'missing', text: "This isn't there any more." })
  expect(problemOf({ kind: 'unknown', message: 'No answer in time.' })).toEqual({ kind: 'unreachable', text: "Couldn't reach Seal." })
})

it("never shows the gateway's own error text; says what kind of failure it was by its status", () => {
  const leaky = 'exec error: Host key verification failed for build@10.0.0.7 (see /home/u/.seal/exec-known_hosts)'
  const cases: [Parameters<typeof problemOf>[0], string][] = [
    [{ kind: 'failed', status: 500, message: leaky }, "Seal couldn't read this (server error 500)."],
    [{ kind: 'failed', status: 503, message: `I/O error: ${leaky}` }, "Seal couldn't read this (server error 503)."],
    [{ kind: 'refused', status: 400, message: `bad path: ${leaky}` }, "Seal couldn't use this path."],
    [{ kind: 'refused', status: 416, message: leaky }, 'Seal refused this (HTTP 416).'],
    [{ kind: 'failed', message: "Seal's answer couldn't be read." }, "Seal's answer couldn't be read."],
  ]
  for (const [error, text] of cases) {
    const p = problemOf(error)
    expect(p).toEqual({ kind: 'other', text })
    expect(p.text).not.toMatch(/exec error|known_hosts|10\.0\.0\.7|\.seal|I\/O/)
  }

  // 502 is its own wording, and it leaks nothing either.
  const machine = problemOf({ kind: 'failed', status: 502, message: `I/O error: ${leaky}` })
  expect(machine).toEqual({ kind: 'machine', text: "Seal couldn't reach the execution machine." })
  expect(machine.text).not.toMatch(/exec error|known_hosts|10\.0\.0\.7|\.seal|I\/O/)
})

it('says the execution machine could not be reached, and not that the location is off limits', () => {
  const p = problemOf({ kind: 'failed', status: 502, message: 'execution machine unreachable' })
  expect(p).toEqual({ kind: 'machine', text: "Seal couldn't reach the execution machine." })
  // It is the machine, not the path: a retry may well work.
  expect(p.text).not.toMatch(/location|allowed|show/i)
})
