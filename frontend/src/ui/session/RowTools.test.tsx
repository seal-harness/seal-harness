import { fireEvent, render, screen } from '@testing-library/react'
import type { StepsRow as Steps } from '../../core/transcript/steps'
import { AuditContext, ForkContext, type Audit } from './RowTools'
import { RawJsonDialog } from './RawJsonDialog'
import { StepsRow } from './StepsRow'

const steps: Steps = {
  kind: 'steps', key: 'steps-1-t1', sessionId: 's1', entry: '2', at: '', streaming: false, failed: 0, ms: null, machine: null,
  ran: 'FILE_WRITE',
  steps: [{ key: '1-t1', name: 'WRITE_FILE', label: 'FILE_WRITE', input: 'a.txt', full: '{\n  "path": "a.txt",\n  "content": "line one\\nline two"\n}', anchor: 'tc-t1', entry: '1', result: 'ok', parts: [{ text: 'ok', more: null }], done: true, failed: false }],
}

function withAudit(ui: React.ReactNode) {
  const said: string[] = []
  const audit: Audit = {
    copyLink: (a) => { said.push(`link ${a}`); return Promise.resolve(true) },
    showRaw: (e, t) => { said.push(`raw ${e} ${t}`) },
  }
  render(<AuditContext.Provider value={audit}>{ui}</AuditContext.Provider>)
  return said
}

it("a step shows its whole input when asked, and offers a link to it and its entry as recorded", async () => {
  const said = withAudit(<StepsRow row={steps} />)
  fireEvent.click(screen.getByRole('button', { name: /1 step/ }))
  fireEvent.click(screen.getByRole('button', { name: 'Show input' }))
  expect(screen.getByLabelText('Input of WRITE_FILE')).toHaveTextContent('"content": "line one\\nline two"')
  fireEvent.click(screen.getByRole('button', { name: 'Copy link to this step' }))
  fireEvent.click(screen.getByRole('button', { name: 'Show the recorded JSON of this step' }))
  expect(await screen.findByText('Link copied')).toBeInTheDocument()
  expect(said).toEqual(['link tc-t1', 'raw 1 Step WRITE_FILE'])
})

it('a link to a step opens its row with the input and result shown', () => {
  render(<StepsRow row={steps} target="1-t1" />)
  expect(screen.getByLabelText('Input of WRITE_FILE')).toBeInTheDocument()
  expect(screen.getByLabelText('Result of WRITE_FILE')).toHaveTextContent('ok')
})

it('the recorded JSON shows as a tree with JSON in strings opened, or as text, and Escape closes it', () => {
  let closed = 0
  render(<RawJsonDialog title="Message from You" text={'{"payload":"{\\"model\\":\\"llama3.2\\"}","n":1}'} onClose={() => { closed++ }} />)
  const tree = screen.getByLabelText('Formatted JSON')
  expect(tree).toHaveTextContent('"model": "llama3.2"')
  fireEvent.click(screen.getByRole('tab', { name: 'Raw' }))
  expect(screen.getByRole('tabpanel')).toHaveTextContent('"model": "llama3.2"')
  fireEvent.keyDown(screen.getByRole('tabpanel'), { key: 'Escape' })
  expect(closed).toBe(1)
})

it('every step offers "Branch session from here" with the branch icon, a link to the fork draft at its point', () => {
  window.history.replaceState(null, '', '/sessions/s1')
  const two: Steps = { ...steps, steps: [{ ...steps.steps[0]!, forkAt: 3 }, { ...steps.steps[0]!, key: '1-t2', name: 'SHELL', anchor: 'tc-t2', failed: true, forkAt: 5 }] }
  render(<ForkContext.Provider value={(at) => ({ page: 'fork', id: 's1', at })}><StepsRow row={two} /></ForkContext.Provider>)
  fireEvent.click(screen.getByRole('button', { name: /2 steps/ }))
  const links = screen.getAllByRole('link', { name: 'Branch session from here' })
  expect(links).toHaveLength(2)
  for (const b of links) expect(b.querySelector('svg[data-icon="branch"]')).not.toBeNull()
  expect(links[1]).toHaveAttribute('href', '/sessions/s1/fork/5')
  expect(fireEvent.click(links[1]!, { ctrlKey: true })).toBe(true)
  expect(window.location.pathname).toBe('/sessions/s1')
  fireEvent.click(links[1]!)
  expect(window.location.pathname).toBe('/sessions/s1/fork/5')
})

it('closed, the row shows its one step worked and names what ran', () => {
  render(<StepsRow row={steps} />)
  const toggle = screen.getByRole('button', { name: /^1 step/ })
  expect(toggle).toHaveTextContent('1 step')
  expect(toggle).toHaveTextContent('FILE_WRITE')
  // The counts are icons, which a screen reader still reads.
  expect(screen.getByRole('img', { name: '1 done' })).toBeInTheDocument()
  expect(screen.queryByRole('img', { name: /failed/ })).toBeNull()
})

it('closed, a row with a failure counts it, keeps the duration, and names what ran', () => {
  const mixed: Steps = {
    ...steps, failed: 1, ms: 4200, ran: 'git \u00d73 \u00b7 rg \u00b7 FILE_READ \u00d72',
    steps: [{ ...steps.steps[0]!, failed: false }, { ...steps.steps[0]!, key: '1-t2', label: 'git', failed: true }],
  }
  render(<StepsRow row={mixed} />)
  const toggle = screen.getByRole('button', { name: /^2 steps/ })
  expect(toggle).toHaveTextContent('4.2 s')
  expect(toggle).toHaveTextContent('git \u00d73 \u00b7 rg \u00b7 FILE_READ \u00d72')
  expect(screen.getByRole('img', { name: '1 done' })).toBeInTheDocument()
  expect(screen.getByRole('img', { name: '1 failed' })).toBeInTheDocument()
})

it('closed, what ran takes the spare width and the tallies sit at the far right', () => {
  const mixed: Steps = {
    ...steps, failed: 1, ms: 4200, ran: 'git \u00d73 \u00b7 rg \u00b7 FILE_READ \u00d72',
    steps: [{ ...steps.steps[0]!, failed: false }, { ...steps.steps[0]!, key: '1-t2', label: 'git', failed: true }],
  }
  render(<StepsRow row={mixed} />)
  const toggle = screen.getByRole('button', { name: /^2 steps/ })
  // The preview grows into the space; the tallies and duration are pushed to the
  // end, in that order, so the right edge reads the same on every row.
  const preview = toggle.querySelector('.clip')
  expect(preview).toHaveTextContent('git \u00d73 \u00b7 rg \u00b7 FILE_READ \u00d72')
  expect(preview).toHaveClass('grow')
  const end = toggle.querySelectorAll('.push')
  expect([...end].map((e) => e.getAttribute('aria-label') ?? e.textContent)).toEqual(['1 done', '1 failed', '4.2 s'])
  // The count of steps stays next to the preview, at the left.
  expect(toggle.firstElementChild?.tagName).toBe('svg')
  expect((toggle.children[1] as HTMLElement).textContent).toBe('2 steps')
})

it('opened, the row is one box: the summary stays, and the steps follow inside it', () => {
  render(<StepsRow row={steps} />)
  const toggle = screen.getByRole('button', { name: /^1 step/ })
  const box = toggle.parentElement!
  // Closed, the box holds only the summary.
  expect(box.querySelector('[aria-label="Steps"]')).toBeNull()
  fireEvent.click(toggle)
  // Opened, the steps are in the same box as the summary, below it: one border,
  // not a second frame around the list.
  const list = screen.getByRole('list', { name: 'Steps' })
  expect(box.contains(toggle)).toBe(true)
  expect(list.parentElement).toBe(box)
  expect(toggle.nextElementSibling).toBe(list)
  expect(box.dataset.stepsBox).toBe('')
  // The list is part of the box's frame: no border of its own on the sides.
  expect(getComputedStyle(list).borderLeftWidth).toBe('0px')
  expect(getComputedStyle(list).borderRightWidth).toBe('0px')
})

it('the summary reads from the left: nothing in it is centred', () => {
  render(<StepsRow row={{ ...steps, ran: 'git \u00d73 \u00b7 rg' }} />)
  const toggle = screen.getByRole('button', { name: /^1 step/ })
  // The button is a flex row; a UA button would otherwise centre its text.
  expect(toggle).toHaveStyle({ textAlign: 'left' })
  for (const child of toggle.children) expect(child).not.toHaveStyle({ textAlign: 'center' })
})

it('a link to a step still marks that step, now inside the single box', () => {
  render(<StepsRow row={steps} target="1-t1" />)
  const box = screen.getByRole('button', { name: /^1 step/ }).parentElement!
  const item = screen.getByRole('list', { name: 'Steps' }).querySelector('li')!
  expect(box.contains(item)).toBe(true)
  expect(item).toHaveClass('is-target')
  // The row itself is marked, as before, so a link still lands on it.
  expect(screen.getByRole('article')).toHaveClass('is-target')
})
