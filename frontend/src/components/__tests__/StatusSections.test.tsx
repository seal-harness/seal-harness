import { describe, it, expect, vi } from 'vitest'
import { render, screen, fireEvent } from '@testing-library/react'
import { StatusSections } from '../StatusSections'
import type { SessionInfo, SessionStatus } from '../../types'
import type { StatusSection } from '../../types/stream'

function makeSession(id: string, extra: Partial<SessionInfo> = {}): SessionInfo {
  return {
    id,
    agent: null,
    runtime: 'session:anthropic',
    model: 'claude-sonnet-4',
    repoUrl: null,
    lastActive: '2026-12-01T12:00:00Z',
    createdAt: '2026-12-01T12:00:00Z',
    description: id,
    autoSummary: null,
    firstMessageSnippet: null,
    channel: 'web',
    machine: 'local',
    channelUserId: null,
    lastUserMessageAt: null,
    ...extra,
  }
}

function renderSections(
  sections: StatusSection[],
  overrides: Partial<React.ComponentProps<typeof StatusSections>> = {},
) {
  const onSelectSession = vi.fn()
  const onSetStatus = vi.fn()
  render(
    <StatusSections
      sections={sections}
      statusOf={(id) =>
        sections.find((s) => s.sessions.some((x) => x.id === id))?.status
      }
      selectedId={null}
      onSelectSession={onSelectSession}
      onSetStatus={onSetStatus}
      fields={[]}
      {...overrides}
    />,
  )
  return { onSelectSession, onSetStatus }
}

const two = (status: SessionStatus, ids: string[]): StatusSection => ({
  status,
  sessions: ids.map((id) => makeSession(id, { sessionStatus: status })),
})

describe('StatusSections', () => {
  it('shows one header per non-empty section, with its name and count', () => {
    renderSections([two('backlog', ['a', 'b']), two('icebox', ['c'])])
    expect(screen.getByTestId('status-header-backlog').textContent).toContain('Backlog (2)')
    expect(screen.getByTestId('status-header-icebox').textContent).toContain('Icebox (1)')
  })

  it('renders no header for an empty section', () => {
    renderSections([two('backlog', [])])
    expect(screen.queryByTestId('status-header-backlog')).toBeNull()
    expect(screen.queryByTestId('status-sections')).toBeNull()
  })

  it('renders nothing at all when every section is empty', () => {
    renderSections([])
    expect(screen.queryByTestId('status-sections')).toBeNull()
  })

  it('starts fully collapsed', () => {
    renderSections([two('backlog', ['a'])])
    expect(screen.queryByText('a')).toBeNull()
  })

  it('expands a section on header click', () => {
    renderSections([two('backlog', ['a'])])
    fireEvent.click(screen.getByTestId('status-header-backlog'))
    expect(screen.getByText('a')).toBeTruthy()
  })

  it('opening one section collapses the other (accordion)', () => {
    renderSections([two('backlog', ['a']), two('icebox', ['b'])])
    fireEvent.click(screen.getByTestId('status-header-backlog'))
    expect(screen.getByText('a')).toBeTruthy()
    fireEvent.click(screen.getByTestId('status-header-icebox'))
    expect(screen.queryByText('a')).toBeNull()
    expect(screen.getByText('b')).toBeTruthy()
  })

  it('toggles a section closed when its header is clicked again', () => {
    renderSections([two('backlog', ['a'])])
    const header = screen.getByTestId('status-header-backlog')
    fireEvent.click(header)
    fireEvent.click(header)
    expect(screen.queryByText('a')).toBeNull()
  })

  it('resets the open section when its group disappears', () => {
    // Otherwise the accordion renders an open, empty, 50%-maxHeight box.
    const sections = [two('backlog', ['a'])]
    const { rerender } = render(
      <StatusSections
        sections={sections}
        statusOf={() => 'backlog'}
        selectedId={null}
        onSelectSession={() => {}}
        onSetStatus={() => {}}
        fields={[]}
      />,
    )
    fireEvent.click(screen.getByTestId('status-header-backlog'))
    expect(screen.getByText('a')).toBeTruthy()
    rerender(
      <StatusSections
        sections={[]}
        statusOf={() => undefined}
        selectedId={null}
        onSelectSession={() => {}}
        onSetStatus={() => {}}
        fields={[]}
      />,
    )
    expect(screen.queryByTestId('status-sections')).toBeNull()
  })

  it('every expanded row carries its status pill and a status menu', () => {
    renderSections([two('backlog', ['a'])])
    fireEvent.click(screen.getByTestId('status-header-backlog'))
    const pill = screen.getByTestId('session-status-pill-a')
    expect(pill.textContent).toBe('Backlog')
    expect(screen.getByTestId('session-status-a')).toBeTruthy()
  })

  it('a row menu fires onSetStatus with the row id and the chosen status', () => {
    const { onSetStatus } = renderSections([two('backlog', ['a'])])
    fireEvent.click(screen.getByTestId('status-header-backlog'))
    fireEvent.click(screen.getByTestId('session-status-a'))
    fireEvent.click(screen.getByText('Finished'))
    expect(onSetStatus).toHaveBeenCalledWith('a', 'finished')
  })

  it('selecting a row calls onSelectSession', () => {
    const { onSelectSession } = renderSections([two('backlog', ['a'])])
    fireEvent.click(screen.getByTestId('status-header-backlog'))
    fireEvent.click(screen.getByText('a'))
    expect(onSelectSession).toHaveBeenCalledWith('a')
  })

  it('no session id renders twice within one section', () => {
    // The uniqueness guard. Sections are an accordion, so only one is open at
    // a time — the cross-section case is covered by the server-side
    // "exactly one place" assertion (ApiSpec) plus the partition properties.
    renderSections([
      two('backlog', ['a', 'b']),
      two('finished', ['c']),
      two('archived', ['d']),
    ])
    fireEvent.click(screen.getByTestId('status-header-backlog'))
    expect(screen.getAllByText('a')).toHaveLength(1)
    expect(screen.getAllByText('b')).toHaveLength(1)
  })

  it('a session id never appears in two sections at once', () => {
    // Feed the same session into two groups (a buggy frame): the row must not
    // render twice while both are open. Only one group can be open, so this
    // asserts the weaker but real property.
    renderSections([
      two('backlog', ['dup']),
      two('finished', ['dup']),
    ])
    fireEvent.click(screen.getByTestId('status-header-backlog'))
    expect(screen.getAllByText('dup')).toHaveLength(1)
  })

  it('the header status agrees with each row\'s own sessionStatus', () => {
    renderSections([two('finished', ['a'])])
    fireEvent.click(screen.getByTestId('status-header-finished'))
    expect(screen.getByTestId('session-status-pill-a').textContent).toBe('Finished')
  })
})
