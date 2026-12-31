/**
 * The machine name sits ONCE, in the block header — never repeated on the
 * rows inside it. Run in the real browser so the block is opened the way a
 * reader opens it, and the rows inside really exist.
 */
import { afterEach, expect, it } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import type { StepsRow as Steps, Step } from '../../core/transcript/steps'
import { AuditContext, ForkContext, type Audit } from './RowTools'
import { StepsRow } from './StepsRow'

afterEach(cleanup)

const step = (key: string): Step => ({
  key, name: 'SHELL', label: 'SHELL', input: 'make', full: '{"command":"make"}',
  anchor: `tc-${key}`, entry: '1', result: 'ok', parts: [{ text: 'ok', more: null }],
  done: true, failed: false,
})

const row = (machine: Steps['machine'], steps: Step[]): Steps => ({
  kind: 'steps', key: 'steps-1-t1', sessionId: 's1', entry: '2', at: '', streaming: false,
  failed: 0, ms: 1500, machine, ran: 'SHELL', steps,
})

const audit: Audit = { copyLink: () => Promise.resolve(true), showRaw: () => {} }

const mount = (r: Steps) => render(
  <AuditContext.Provider value={audit}>
    <ForkContext.Provider value={(at) => ({ page: 'fork', id: 's1', at })}>
      <StepsRow row={r} />
    </ForkContext.Provider>
  </AuditContext.Provider>,
)

it('names the machine once in the block header and never on a row inside', () => {
  const { container } = mount(row({ name: 'local', ran: true }, [step('t1'), step('t2'), step('t3')]))
  // Open the block: the rows inside only exist once it is open, so a closed
  // block could never show a repetition and the assertion would be vacuous.
  fireEvent.click(screen.getByRole('button', { name: /3 steps/ }))
  const rows = screen.getByRole('list', { name: 'Steps' })
  expect(rows.children.length).toBe(3)
  const header = screen.getByRole('button', { name: /3 steps/ })
  expect(header.textContent?.split('local').length).toBe(2)
  // nowhere else on the page: not on any of the rows, not in any aria-label
  expect(container.textContent?.split('local').length).toBe(2)
  expect(screen.queryAllByTitle('local').length).toBe(1)
})
