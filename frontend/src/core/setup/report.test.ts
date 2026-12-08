import { setupReport } from './report'

const MARK = 'zqxmarker'
const build = { version: '0.9.2', commit: 'a1b2c3d4e5f6', system: 'linux-x86_64' }

it('holds the step, the request, the answer and the cause by code, and the preview rows are the copied text', () => {
  const r = setupReport({ step: 'vault', request: 'POST /api/setup/vault', status: 422, code: 'age_missing', at: Date.UTC(2026, 10, 30, 14, 2, 4) }, build)
  expect(r.rows).toEqual([
    ['Seal version', '0.9.2 (a1b2c3d), linux-x86_64'],
    ['Step', 'Create your vault'],
    ['Request', 'POST /api/setup/vault'],
    ['Answer', 'HTTP 422'],
    ['Cause', 'The encryption tool is not installed'],
    ['Cause code', 'age_missing'],
    ['Time', '2026-11-30 14:02:04 UTC'],
  ])
  expect(r.text).toBe(r.rows.map(([k, v]) => `${k}: ${v}`).join('\n'))
  expect(r.leftOut).toBe('Left out: keys, addresses, file paths and the text Seal or the provider sent')
})

it('names a built-in provider only, and never passes on free text', () => {
  const r = setupReport({ step: 'connect', request: `POST /api/providers/${MARK}/test`, code: `provider-${MARK}`, provider: `${MARK}-x`, at: 0 }, { version: MARK, commit: MARK, system: MARK })
  expect(r.text).not.toContain(MARK)
  expect(r.text).toContain('Provider: custom')
  expect(r.text).toContain('Cause code: unrecognised')
  expect(r.text).toContain('Request: POST /api/providers/…/test')
  expect(r.leftOut).toContain('Not available: seal version, answer')

  const known = setupReport({ step: 'connect', request: 'POST /api/providers/ollama-cloud/test', code: 'provider-key-rejected', provider: 'ollama-cloud', at: 0 }, build)
  expect(known.rows).toContainEqual(['Provider', 'ollama-cloud'])
  expect(known.rows).toContainEqual(['Request', 'POST /api/providers/ollama-cloud/test'])
  expect(known.rows).toContainEqual(['Cause', 'The provider refused the API key'])
})

it('names the provider step as the wizard names it, and never as the page that no longer exists', () => {
  // The wizard has four steps and no "Connect it" page: choosing a provider and
  // connecting it are one task. A report that named a page nobody can see would
  // send a maintainer looking for it.
  const r = setupReport({ step: 'connect', request: 'POST /api/providers', code: 'vault_locked', at: 0 }, build)
  expect(r.rows).toContainEqual(['Step', 'Choose a provider'])
  expect(r.text).not.toContain('Connect it')
})
