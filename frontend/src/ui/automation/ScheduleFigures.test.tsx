import { fireEvent, render, screen } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import type { Schedule, ScheduleRun } from '../../core/api/schedules'
import { fieldProblems, type ScheduleFields } from '../../core/automation/schedules'
import { PortsProvider } from '../bind/core'
import { ScheduleFigures } from './ScheduleFigures'
import { ScheduleFormFields } from './ScheduleFormFields'

const sched = (over: Partial<Schedule> = {}): Schedule => ({
  id: 'p1', name: 'check-mail', schedule: '0 3 * * *', timezone: null, kind: 'program',
  message: '', program: '/usr/local/bin/check-mail', args: '', workdir: null, messageAfter: false,
  agentId: null, provider: null, model: null, enabled: true, oneShot: false, lastRun: null,
  runs: 0, failuresInARow: 0, latestRun: null, ...over,
})

const run = (over: Partial<ScheduleRun> = {}): ScheduleRun => ({
  status: 'completed', error: null, output: 'hello', outputChars: 5, endedAt: null, ...over,
})

function show(s: Schedule) {
  const fake = createFakePorts()
  fake.ports.http = () => Promise.resolve({ status: 200, body: [] })
  return render(<PortsProvider ports={fake.ports}><ScheduleFigures schedule={s} /></PortsProvider>)
}

it('a program schedule shows the Last output row and its own figures note', () => {
  show(sched({ latestRun: run() }))
  expect(screen.getByText('Last output')).toBeInTheDocument()
  expect(screen.getByText('hello')).toBeInTheDocument()
  expect(screen.getByText("Each run runs this program. Times are in this browser's time zone.")).toBeInTheDocument()
})

it('a message schedule shows no Last output row and keeps today\'s note', () => {
  show(sched({ kind: 'message', message: 'hi', latestRun: run() }))
  expect(screen.queryByText('Last output')).toBeNull()
  expect(screen.getByText("Each run opens its own session. Times are in this browser's time zone.")).toBeInTheDocument()
})

it('Last output reads Not run yet before any run', () => {
  show(sched({ latestRun: null }))
  // The Last run row reads Not run yet too; the Last output row is the second one.
  expect(screen.getAllByText('Not run yet')).toHaveLength(2)
})

it('Last output reads The program is running while the run is in flight', () => {
  show(sched({ latestRun: run({ status: 'running', output: null, outputChars: null }) }))
  expect(screen.getByText('The program is running.')).toBeInTheDocument()
})

it('Last output reads The last run printed nothing for a blank kept prefix', () => {
  show(sched({ latestRun: run({ output: '   \n', outputChars: 5 }) }))
  expect(screen.getByText('The last run printed nothing')).toBeInTheDocument()
})

it('Last output shows the cut-off line with the total when the output was cut', () => {
  show(sched({ latestRun: run({ output: 'x'.repeat(4000), outputChars: 12340 }) }))
  expect(screen.getByText('… cut off (12,340 characters in all)')).toBeInTheDocument()
})

it('Last output shows the failure text for a failed run, and no printed text', () => {
  show(sched({ latestRun: run({ status: 'failed', error: 'exited with status 2', output: 'some text', outputChars: 9 }) }))
  expect(screen.getByText('The program failed: exited with status 2')).toBeInTheDocument()
  expect(screen.queryByText('some text')).toBeNull()
})

// ---------------------------------------------------------------------------
// WU-8: the form's What-it-runs choice and the program fields
// ---------------------------------------------------------------------------

const fields = (over: Partial<ScheduleFields> = {}): ScheduleFields => ({
  name: 'check-mail', schedule: '0 3 * * *', timezone: '', kind: 'program',
  program: '/usr/local/bin/check-mail', args: '', workdir: '', messageAfter: false,
  agentId: '', provider: '', model: '', message: '', oneShot: false, ...over,
})

function form(f: ScheduleFields, onChange: (patch: Partial<ScheduleFields>) => void = () => undefined) {
  const fake = createFakePorts()
  return render(
    <PortsProvider ports={fake.ports}>
      <ScheduleFormFields f={f} problems={fieldProblems(f)} agents={[]} providers={[]} canBeBlank={{ timezone: true, agentId: true }} onChange={onChange} />
    </PortsProvider>,
  )
}

it('What it runs offers Message an agent and Run a program as a radio group', () => {
  form(fields({ kind: 'message', message: 'hi' }))
  expect(screen.getByRole('radiogroup', { name: 'What it runs' })).toBeInTheDocument()
  expect(screen.getByRole('radio', { name: 'Message an agent' })).toBeChecked()
  expect(screen.getByRole('radio', { name: 'Run a program' })).not.toBeChecked()
})

it('Run a program shows Program, Arguments, Working directory and the message checkbox', () => {
  form(fields())
  expect(screen.getByLabelText('Program')).toHaveValue('/usr/local/bin/check-mail')
  expect(screen.getByLabelText('Arguments')).toBeInTheDocument()
  expect(screen.getByLabelText('Working directory')).toBeInTheDocument()
  expect(screen.getByRole('checkbox', { name: 'Message the agent after the run' })).not.toBeChecked()
  expect(screen.getByText('Empty: your home directory. The program runs on the machine Seal runs on.')).toBeInTheDocument()
  // Unticked: the off hint explains the off state.
  expect(screen.getByText('Off: the program runs without a session.')).toBeInTheDocument()
  // No message fields while the box is unticked.
  expect(screen.queryByLabelText('Message to the agent')).toBeNull()
  expect(screen.queryByLabelText('Agent')).toBeNull()
  expect(screen.queryByLabelText('Provider')).toBeNull()
})

it('ticking Message the agent after the run reveals the message fields with the requirement hint', () => {
  form(fields({ messageAfter: true }))
  expect(screen.getByLabelText('Message to the agent')).toBeInTheDocument()
  expect(screen.getByLabelText('Agent')).toBeInTheDocument()
  expect(screen.getByLabelText('Provider')).toBeInTheDocument()
  expect(screen.getByText('A run that prints something starts a session with what was printed, then your message. A run that prints nothing starts no session.')).toBeInTheDocument()
})

it('a kind switch keeps typed values and re-shows them', () => {
  let got: Partial<ScheduleFields> | null = null
  form(fields({ kind: 'message', message: 'keep me', program: '~/bin/x' }), (p) => { got = p })
  fireEvent.click(screen.getByRole('radio', { name: 'Run a program' }))
  expect(got).toEqual({ kind: 'program' })
})

it('a program field problem is shown beside it and named by aria-describedby', () => {
  form(fields({ program: '' }))
  const p = screen.getByLabelText('Program')
  expect(p).toHaveAttribute('aria-invalid', 'true')
  expect(p).toHaveAccessibleDescription('Add a program to run.')
})
