import { render } from '@testing-library/react'
import type { SessionStatus } from '../../core/sessions/status'
import type { SessionInfo } from '../../core/wire/session'
import { StatusBar } from './StatusBar'

const session = (tokensUsed: number | null): SessionInfo => ({
  id: 's1', agent: 'seal-coder', model: 'gemma4:31b', runtime: 'local', channel: 'web', channelUserId: null, repoUrl: null,
  description: null, autoSummary: null, firstMessageSnippet: 'Hi', createdAt: '', lastActive: '', tokensUsed,
})
const idle: SessionStatus = { state: { s: 'idle' }, waiting: 0, since: null }

it('leaves out every figure the gateway did not send', () => {
  const { container, rerender } = render(<StatusBar session={session(null)} status={idle} />)
  expect(container).toBeEmptyDOMElement()
  rerender(<StatusBar session={session(null)} status={{ state: { s: 'working', turnId: 't1' }, waiting: 0, since: null }} />)
  expect(container).toBeEmptyDOMElement()
  rerender(<StatusBar session={session(42_317)} status={idle} />)
  expect(container).toHaveTextContent(/^42\.3k tokens used$/)
})

it('says since when the turn runs, while it runs', () => {
  const since = new Date(2026, 10, 30, 14, 2).toISOString()
  const { container } = render(<StatusBar session={session(900)} status={{ state: { s: 'working', turnId: 't1' }, waiting: 0, since }} />)
  expect(container).toHaveTextContent('900 tokens used')
  expect(container).toHaveTextContent('Working since 14:02')
})
