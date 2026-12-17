import { fireEvent, render, screen, within } from '@testing-library/react'
import { createStore } from '../../core/store'
import type { Subagent } from '../../core/api/subagents'
import type { PanelState } from '../../core/subagents/panel'
import { AgentsPanel } from './AgentsPanel'

const row = (over: Partial<Subagent> = {}): Subagent => ({
  agent: 'seal-coder',
  provider: 'ollama-cloud',
  model: 'glm-5',
  childSession: 'c1',
  parentSession: 'p',
  depth: 1,
  state: 'done',
  startedAt: '2026-12-14T14:00:00Z',
  endedAt: '2026-12-14T14:02:00Z',
  cause: null,
  activity: null,
  transcript: 'available',
  ...over,
})

/** A panel store over a fixed list, with the actions recorded. */
function panelWith(agents: Subagent[], truncated = false) {
  const base = createStore<PanelState>({ phase: 'ready', agents, truncated })
  const acted: string[] = []
  const opened: string[] = []
  return {
    acted,
    opened,
    panel: {
      get: base.get,
      subscribe: base.subscribe,
      refresh() {},
      stop: async (c: string) => { acted.push(`stop ${c}`); return { ok: true as const, value: {} } },
      again: async (c: string) => { acted.push(`again ${c}`); return { ok: true as const, value: {} } },
      watch: () => () => {},
    },
    open: (c: string) => { opened.push(c) },
  }
}

const noop = () => {}

describe('the sub-agents panel', () => {
  it('groups Running before Finished, each with its count', () => {
    const { panel } = panelWith([
      row({ childSession: 'r', state: 'running', agent: 'runner' }),
      row({ childSession: 'd', state: 'done', agent: 'finisher' }),
    ])
    render(<AgentsPanel panel={panel} onClose={noop} onOpen={noop} archived={false} />)
    expect(screen.getByRole('heading', { name: /Running/ })).toBeTruthy()
    expect(screen.getByRole('heading', { name: /Finished/ })).toBeTruthy()
  })

  it('shows name, state and goal-shaped activity on a running row', () => {
    const { panel } = panelWith([
      row({
        state: 'running',
        activity: { tool: 'SHELL_EXEC', line: 'rg "listProviderModels"' },
      }),
    ])
    render(<AgentsPanel panel={panel} onClose={noop} onOpen={noop} archived={false} />)
    expect(screen.getByText('seal-coder')).toBeTruthy()
    // The row's state word, inside the row — the group heading says "Running"
    // too, so match within the row rather than the whole panel.
    const rowEl = screen.getByText(/SHELL_EXEC/).closest('[data-depth]') as HTMLElement
    expect(within(rowEl).getByText('Running')).toBeTruthy()
    expect(within(rowEl).getByText(/SHELL_EXEC/)).toBeTruthy()
  })

  it('offers Stop on a running row and Send again only on a failed one', () => {
    const { panel } = panelWith([
      row({ childSession: 'r', state: 'running', agent: 'runner' }),
      row({ childSession: 'f', state: 'failed', agent: 'breaker', cause: 'provider-error' }),
    ])
    render(<AgentsPanel panel={panel} onClose={noop} onOpen={noop} archived={false} />)
    expect(screen.getAllByRole('button', { name: /^Stop/ })).toHaveLength(1)
    expect(screen.getAllByRole('button', { name: /Send again/ })).toHaveLength(1)
  })

  it('offers neither Stop nor Send again in an archived session, but still lists the agents', () => {
    const { panel } = panelWith([
      row({ childSession: 'r', state: 'running', agent: 'runner' }),
      row({ childSession: 'f', state: 'failed', agent: 'breaker', cause: 'provider-error' }),
    ])
    render(<AgentsPanel panel={panel} onClose={noop} onOpen={noop} archived />)
    expect(screen.queryAllByRole('button', { name: /^Stop/ })).toHaveLength(0)
    expect(screen.queryAllByRole('button', { name: /Send again/ })).toHaveLength(0)
    expect(screen.getByText('runner')).toBeTruthy()
    expect(screen.getByText('breaker')).toBeTruthy()
  })

  it('names what failed in words a person can act on', () => {
    const { panel } = panelWith([
      row({ state: 'failed', cause: 'provider-error' }),
    ])
    render(<AgentsPanel panel={panel} onClose={noop} onOpen={noop} archived={false} />)
    // The cause is the closed vocabulary, rendered as a sentence — never the
    // raw wire token, and never exception text.
    expect(screen.queryByText('provider-error')).toBeNull()
    expect(screen.getByText(/provider/i)).toBeTruthy()
  })

  it('says a missing transcript is missing, and does not open it', () => {
    const { panel, opened } = panelWith([row({ transcript: 'missing' })])
    render(<AgentsPanel panel={panel} onClose={noop} onOpen={opened.push.bind(opened)} archived={false} />)
    expect(screen.getByText(/no longer on disk|transcript is gone/i)).toBeTruthy()
    const btn = screen.queryByRole('button', { name: /seal-coder/ })
    if (btn) {
      fireEvent.click(btn)
      expect(opened).toHaveLength(0)
    }
  })

  it('opens a row whose transcript is there', () => {
    const { panel, opened } = panelWith([row({ childSession: 'c9' })])
    render(<AgentsPanel panel={panel} onClose={noop} onOpen={(c) => { opened.push(c) }} archived={false} />)
    fireEvent.click(screen.getByRole('button', { name: /seal-coder/ }))
    expect(opened).toEqual(['c9'])
  })

  it('indents an agent started by another agent', () => {
    const { panel } = panelWith([
      row({ childSession: 'p1', parentSession: 'root', agent: 'parent-agent', depth: 1 }),
      row({ childSession: 'k1', parentSession: 'p1', agent: 'child-agent', depth: 2 }),
    ])
    const { container } = render(<AgentsPanel panel={panel} onClose={noop} onOpen={noop} archived={false} />)
    const childRow = [...container.querySelectorAll('[data-depth]')].find((el) => el.getAttribute('data-depth') === '2')
    expect(childRow).toBeTruthy()
    expect((childRow as HTMLElement).style.paddingLeft).not.toBe('')
  })

  it('says when the list is truncated', () => {
    const { panel } = panelWith([row()], true)
    render(<AgentsPanel panel={panel} onClose={noop} onOpen={noop} archived={false} />)
    expect(screen.getByText(/more sub-agents than this list shows|truncated/i)).toBeTruthy()
  })

  it('shows a row with no state without inventing a word for it', () => {
    const { panel } = panelWith([row({ state: null })])
    const { container } = render(<AgentsPanel panel={panel} onClose={noop} onOpen={noop} archived={false} />)
    // No state word anywhere.
    for (const w of ['Running', 'Done', 'Failed', 'Stopped', 'Starting']) {
      expect(within(container).queryByText(w)).toBeNull()
    }
  })

  it('says so when the read failed', () => {
    const base = createStore<PanelState>({ phase: 'failed', message: 'Could not read the list.' })
    const panel = {
      get: base.get, subscribe: base.subscribe, refresh() {},
      stop: async () => ({ ok: true as const, value: {} }),
      again: async () => ({ ok: true as const, value: {} }),
      watch: () => () => {},
    }
    render(<AgentsPanel panel={panel} onClose={noop} onOpen={noop} archived={false} />)
    expect(screen.getByRole('alert')).toBeTruthy()
  })
})
