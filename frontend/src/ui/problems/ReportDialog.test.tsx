import { fireEvent, render, screen } from '@testing-library/react'
import type { ProblemItem } from '../../core/api/problems'
import { createFakePorts } from '../../core/connection/fakePorts'
import { PortsProvider } from '../bind/core'
import { problemReport } from '../../core/problems/report'
import { ReportDialog } from './ReportDialog'

const item: ProblemItem = {
  id: 'p1',
  source: { kind: 'session', id: 's1', label: 'Secret project', available: true },
  cause: { code: 'provider-error', headline: 'x' },
  startedBy: 'web',
  firstAt: '2026-11-30T10:00:00Z',
  lastAt: '2026-11-30T10:00:00Z',
  count: 1,
  sessionId: '20261130-100000-001',
  entryId: null,
  ref: 'ab12',
  providerType: 'ollama',
  detail: null,
  resolved: null,
  reopenedAfter: null,
}

function show(writeText: (t: string) => Promise<void>) {
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } })
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 200, body: { version: '0.9.2', commit: 'a1b2c3d', system: 'linux-x86_64' } })
  render(<PortsProvider ports={fake.ports}><ReportDialog make={(build) => problemReport(item, build)} onClose={() => {}} /></PortsProvider>)
}

it('copies exactly the text it shows, and says so', async () => {
  const copied: string[] = []
  show(async (t) => void copied.push(t))
  const rows = await screen.findByLabelText('Report')
  fireEvent.click(screen.getByRole('button', { name: 'Copy report' }))
  await screen.findByText('Copied')
  const shown = [...rows.children].map((c) => c.textContent).reduce<string[]>((acc, t, i) => (i % 2 ? [...acc.slice(0, -1), `${acc[acc.length - 1]}: ${t}`] : [...acc, t ?? '']), [])
  expect(copied).toEqual([shown.join('\n')])
  expect(copied[0]).not.toContain('Secret project')
  expect(copied[0]).not.toContain(item.sessionId)
  expect(screen.getByRole('button', { name: 'Copy again' })).toBeVisible()
})

it('a refused clipboard shows the text selected and never says "Copied"', async () => {
  show(() => Promise.reject(new Error('denied')))
  await screen.findByLabelText('Report')
  fireEvent.click(screen.getByRole('button', { name: 'Copy report' }))
  expect(await screen.findByText(/didn't allow copying/)).toBeVisible()
  expect((screen.getByLabelText('Report text') as HTMLTextAreaElement).value).toContain('Cause code: provider-error')
  expect(screen.queryByText('Copied')).toBeNull()
})
