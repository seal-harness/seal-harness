import { fireEvent, render, screen } from '@testing-library/react'
import { vi } from 'vitest'
import { createFakePorts } from '../../core/connection/fakePorts'
import { PortsProvider } from '../bind/core'
import { MarkResolved } from './MarkResolved'

function show() {
  const fake = createFakePorts()
  const onDone = vi.fn()
  const onCheck = vi.fn()
  render(<PortsProvider ports={fake.ports}><MarkResolved problemId="p_1" onDone={onDone} onCheck={onCheck} /></PortsProvider>)
  return { ...fake, onDone, onCheck }
}

const answer = { already: false, version: 2, item: {
  id: 'p_1', source: { kind: 'session', id: 's1', label: null, available: true }, cause: { code: 'other', headline: 'x' },
  startedBy: 'web', firstAt: '2026-11-30T10:00:00Z', lastAt: '2026-11-30T10:00:00Z', count: 1, sessionId: 's1',
  entryId: null, ref: null, providerType: null, detail: null, resolved: { at: '2026-11-30T11:00:00Z', how: 'marked' }, reopenedAfter: null,
} }

it('marks the problem resolved once and has the list read again', async () => {
  const t = show()
  t.answerHttp(() => ({ status: 200, body: answer }))
  fireEvent.click(screen.getByRole('button', { name: 'Mark resolved' }))
  expect(await screen.findByRole('status')).toHaveTextContent('Marked resolved')
  expect(t.onDone).toHaveBeenCalledTimes(1)
  expect(t.requests.map((r) => [r.method, r.path])).toEqual([['POST', '/api/problems/p_1/resolve']])
})

it("shows Seal's refusal beside the button and keeps the button", async () => {
  const t = show()
  t.answerHttp(() => ({ status: 403, body: { error: 'x', code: 'person_required' } }))
  fireEvent.click(screen.getByRole('button', { name: 'Mark resolved' }))
  expect(await screen.findByRole('status')).toHaveTextContent("Seal refused this: this browser isn't allowed to mark problems as resolved.")
  expect(screen.getByRole('button', { name: 'Mark resolved' })).toBeEnabled()
  expect(t.onDone).not.toHaveBeenCalled()
})

it('with no answer says it could not confirm, and Check again reads the list', async () => {
  const t = show()
  t.answerHttp(() => Promise.reject(new Error('network')))
  fireEvent.click(screen.getByRole('button', { name: 'Mark resolved' }))
  expect(await screen.findByRole('status')).toHaveTextContent("We couldn't confirm this.")
  fireEvent.click(screen.getByRole('button', { name: 'Check again' }))
  expect(t.onCheck).toHaveBeenCalledTimes(1)
})
