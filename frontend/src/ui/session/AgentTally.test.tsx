import { render, screen } from '@testing-library/react'
import type { Subagent } from '../../core/api/subagents'
import { tally } from '../../core/subagents/panel'
import { AgentTally } from './AgentTally'

const row = (state: Subagent['state']): Subagent => ({
  agent: 'a',
  provider: null,
  model: null,
  childSession: `c-${Math.random()}`,
  parentSession: 'p',
  depth: 1,
  state,
  startedAt: '2026-12-14T14:00:00Z',
  endedAt: null,
  cause: null,
  activity: null,
  transcript: 'available',
})

describe('the sub-agent tally', () => {
  it('omits a counter whose count is zero', () => {
    render(<AgentTally counts={tally([row('running')])} />)
    expect(screen.getByText('1')).toBeTruthy()
    // One counter drawn, so one accessible name — the zeros are not rendered
    // at all, rather than drawn empty.
    expect(screen.queryByTitle('0 done')).toBeNull()
    expect(screen.queryByTitle('0 failed')).toBeNull()
  })

  it('names each counter in words, so colour is never the only carrier', () => {
    render(<AgentTally counts={tally([row('running'), row('running'), row('done')])} />)
    expect(screen.getByTitle('2 running')).toBeTruthy()
    expect(screen.getByTitle('1 done')).toBeTruthy()
  })

  it('gives each counter an accessible name of the number and the word', () => {
    render(<AgentTally counts={tally([row('failed'), row('stopped')])} />)
    // Both count as failed under the frozen three-counter rule.
    expect(screen.getByLabelText('2 failed')).toBeTruthy()
  })

  it('says how many rows have no state, rather than counting them as anything', () => {
    render(<AgentTally counts={tally([row(null), row(null), row('done')])} />)
    expect(screen.getByTitle('2 unknown')).toBeTruthy()
  })

  it('draws nothing at all when there are no rows', () => {
    const { container } = render(<AgentTally counts={tally([])} />)
    expect(container.firstChild).toBeNull()
  })

  it('keeps the counter order fixed: running, done, failed', () => {
    render(<AgentTally counts={tally([row('failed'), row('done'), row('running')])} />)
    const names = screen.getAllByTitle(/^1 /).map((el) => el.getAttribute('title'))
    expect(names).toEqual(['1 running', '1 done', '1 failed'])
  })
})
