import { render, screen } from '@testing-library/react'
import type { StepsRow as Steps } from '../../core/transcript/steps'
import type { MachineFate } from '../../core/wire/entry'
import { AuditContext, ForkContext, type Audit } from './RowTools'
import { StepsRow } from './StepsRow'

const oneStep: Steps['steps'][number] = {
  key: '1-t1', name: 'SHELL', label: 'SHELL', input: 'make', full: '{"command":"make"}',
  anchor: 'tc-t1', entry: '1', result: 'ok', parts: [{ text: 'ok', more: null }],
  done: true, failed: false,
}

const row = (machine: MachineFate | null, steps: Steps['steps'] = [oneStep]): Steps => ({
  kind: 'steps', key: 'steps-1-t1', sessionId: 's1', entry: '2', at: '', streaming: false,
  failed: 0, ms: null, machine, ran: 'SHELL', steps,
})

const audit: Audit = { copyLink: () => Promise.resolve(true), showRaw: () => {} }

function renderRow(r: Steps) {
  return render(
    <AuditContext.Provider value={audit}>
      <ForkContext.Provider value={(at) => ({ page: 'fork', id: 's1', at })}>
        <StepsRow row={r} />
      </ForkContext.Provider>
    </AuditContext.Provider>,
  )
}

it('a machine that ran is not marked as failed', () => {
  renderRow(row({ name: 'local', ran: true }))
  expect(screen.getByTitle('local').className).not.toContain('bad')
})

it('the header names the machine the block ran on, once', () => {
  const two = [oneStep, { ...oneStep, key: '1-t2', anchor: 'tc-t2' }]
  const { container } = renderRow(row({ name: 'local', ran: true }, two))
  const header = screen.getByRole('button', { name: /2 steps/ })
  expect(header).toHaveTextContent('local')
  // stated once in the header, never repeated on the rows inside
  expect(container.textContent?.split('local').length).toBe(2)
  expect(header.textContent?.split('local').length).toBe(2)
})

it('a machine-less block renders exactly as before (no heading text)', () => {
  renderRow(row(null))
  const header = screen.getByRole('button', { name: /1 step/ })
  expect(header).not.toHaveTextContent('on')
  expect(header.textContent).not.toContain('local')
})

it('a call that could not run reads "not on <name>" in the failure colour', () => {
  renderRow(row({ name: 'alpha', ran: false }))
  const header = screen.getByRole('button', { name: /1 step/ })
  expect(header).toHaveTextContent('not on alpha')
  const span = screen.getByTitle('alpha')
  expect(span.className).toContain('bad')
  expect(span.className).toContain('mono')
})

it('a long machine name is clipped and carries a title so it cannot crush the rest', () => {
  const long = 'a'.repeat(64)
  renderRow(row({ name: long, ran: true }))
  const span = screen.getByTitle(long)
  expect(span.className).toContain('clip')
  expect(span.className).toContain('mono')
})

it('a name longer than the cap is cut to 64 characters', () => {
  const long = 'b'.repeat(200)
  renderRow(row({ name: long, ran: true }))
  const span = screen.getByTitle('b'.repeat(64))
  expect(span.textContent).toBe('b'.repeat(64))
})

it('a hostile machine name renders as text, never as markup', () => {
  const hostile = '<img src=x onerror=alert(1)>\u202e\n'
  renderRow(row({ name: hostile, ran: true }))
  const header = screen.getByRole('button', { name: /1 step/ })
  expect(header.textContent).toContain('<img src=x onerror=alert(1)>')
  expect(header.querySelector('img')).toBeNull()
  expect(header.textContent).not.toContain('\u202e')
  expect(header.textContent).not.toContain('\n')
})

it('a bidi override inside a name is dropped, not turned into a space', () => {
  renderRow(row({ name: 'al\u202epha', ran: true }))
  expect(screen.getByRole('button', { name: /1 step/ })).toHaveTextContent('alpha')
})

it('a name that is empty after sanitising is treated as no machine', () => {
  renderRow(row({ name: '   ', ran: true }))
  const header = screen.getByRole('button', { name: /1 step/ })
  expect(header.textContent).not.toContain('on')
})
