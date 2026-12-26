import { fireEvent, render, screen } from '@testing-library/react'
import { EMPTY_AGENT, type AgentFields } from '../../core/settings/agents'
import { AgentForm, type AgentFacts } from './AgentForm'

const facts: AgentFacts = { providers: [], models: [{ provider: 'ollama', model: 'gemma4:12b' }], tools: ['FILE_READ', 'SHELL_EXEC'] }

it("ticks the agent's tools and marks the ones that aren't in Seal's list", () => {
  render(<AgentForm id="t" f={{ ...EMPTY_AGENT, name: 'r', tools: ['FILE_READ', 'SKILL_LOAD'] }} onChange={() => undefined} facts={facts} renames />)
  expect(screen.getByText(/Not in Seal's list of tools: SKILL_LOAD\./)).toBeInTheDocument()
  expect(screen.getByRole('checkbox', { name: 'SKILL_LOAD' })).toBeChecked()
  expect(screen.getByRole('checkbox', { name: 'SKILL_LOAD' }).closest('label')).toHaveClass('warn')
  expect(screen.getByRole('checkbox', { name: 'FILE_READ' })).toBeChecked()
  expect(screen.getByRole('checkbox', { name: 'SHELL_EXEC' })).not.toBeChecked()
})

it('ticking a tool keeps the order Seal offers them in; All tools hides the ticks', () => {
  let got: AgentFields | null = null
  const f = { ...EMPTY_AGENT, name: 'r', tools: ['SHELL_EXEC'] }
  const { rerender } = render(<AgentForm id="t" f={f} onChange={(n) => { got = n }} facts={facts} renames />)
  fireEvent.click(screen.getByRole('checkbox', { name: 'FILE_READ' }))
  expect(got!.tools).toEqual(['FILE_READ', 'SHELL_EXEC'])
  rerender(<AgentForm id="t" f={{ ...f, tools: 'all' }} onChange={() => undefined} facts={facts} renames />)
  expect(screen.queryByRole('checkbox', { name: 'FILE_READ' })).toBeNull()
})

it("suggests the chosen provider's models", () => {
  const { container } = render(<AgentForm id="t" f={{ ...EMPTY_AGENT, provider: 'ollama' }} onChange={() => undefined} facts={facts} renames={false} />)
  expect([...container.querySelectorAll('#tModelList option')].map((o) => o.getAttribute('value'))).toEqual(['gemma4:12b'])
})

it('checks the group while it is typed, and asks to change a group kept from before the rule', () => {
  const { rerender } = render(<AgentForm id="t" f={{ ...EMPTY_AGENT, group: 'a.b' }} onChange={() => undefined} facts={facts} renames={false} />)
  expect(screen.getByLabelText('Group')).toHaveAttribute('aria-invalid', 'true')
  expect(screen.getByLabelText('Group')).toHaveAccessibleDescription(/plain name/)
  rerender(<AgentForm id="t" f={{ ...EMPTY_AGENT, group: 'a.b' }} onChange={() => undefined} facts={facts} renames savedGroup="a.b" />)
  expect(screen.getByLabelText('Group')).toHaveAccessibleDescription(/Change it to save/)
  rerender(<AgentForm id="t" f={{ ...EMPTY_AGENT, group: 'team' }} onChange={() => undefined} facts={facts} renames savedGroup="a.b" />)
  expect(screen.getByLabelText('Group')).not.toHaveAttribute('aria-invalid')
})
