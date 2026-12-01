import type { ProblemItem } from '../api/problems'
import { problemReport } from './report'

const MARK = 'zqxmarker'

/** A problem with a unique marker in every name, id and free text a person or a failure could put there. */
const marked: ProblemItem = {
  id: `p-${MARK}`,
  source: { kind: 'schedule', id: `${MARK}-job`, label: `nightly ${MARK}`, available: true },
  cause: { code: 'provider-rate-limited', headline: `raw ${MARK} text` },
  startedBy: 'schedule',
  firstAt: '2026-11-29T02:00:05Z',
  lastAt: '2026-11-30T02:02:04Z',
  count: 2,
  sessionId: `20261130-${MARK}`,
  entryId: '4184',
  ref: 'ab12cd34',
  providerType: `${MARK}-provider`,
  detail: `the provider returned HTTP 400: ${MARK}`,
  resolved: null,
  reopenedAfter: null,
}

it('holds only approved fields, and the preview rows are exactly the copied text', () => {
  const r = problemReport(marked, { version: '0.9.2', commit: 'a1b2c3d4e5f6', system: 'linux-x86_64' })
  expect(r.rows).toEqual([
    ['Seal version', '0.9.2 (a1b2c3d), linux-x86_64'],
    ['Source', 'schedule'],
    ['Provider', 'custom'],
    ['Cause', 'The provider refused the request: too many requests'],
    ['Cause code', 'provider-rate-limited (HTTP 429)'],
    ['Reference', 'ab12cd34'],
    ['Entry', '4184'],
    ['Time', '2026-11-30 02:02:04 UTC'],
    ['Happened', '2 times, first 2026-11-29 02:00:05 UTC'],
  ])
  expect(r.text).toBe(r.rows.map(([k, v]) => `${k}: ${v}`).join('\n'))
  expect(`${r.text}\n${r.leftOut}`).not.toContain(MARK)
  expect(r.text).not.toContain(marked.sessionId!)
  expect(r.leftOut).toBe('Left out: names, message text, files, secrets and the session id')
})

it('leaves out what it does not have and says so, and never passes on free text', () => {
  const r = problemReport({
    ...marked,
    cause: { code: `other:${MARK}`, headline: MARK },
    ref: `has spaces ${MARK}`,
    entryId: null,
    providerType: null,
    source: { ...marked.source, kind: MARK },
    count: 1,
  }, { version: `0.9 ${MARK}`, commit: MARK, system: MARK })
  expect(r.text).not.toContain(MARK)
  expect(r.text).toContain('Cause code: unrecognised')
  expect(r.text).toContain('Happened: once')
  expect(r.leftOut).toBe('Left out: names, message text, files, secrets and the session id. Not available: seal version, source, provider, reference, entry')
})
