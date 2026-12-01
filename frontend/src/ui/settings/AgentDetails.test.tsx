import { render, screen } from '@testing-library/react'
import type { Agent } from '../../core/api/agents'
import { PortsProvider } from '../bind/core'
import { portsAnswering } from '../setup/testing'
import { AgentDetails } from './AgentDetails'

const agent = (tools: Agent['tools']): Agent => ({
  id: 'reviewer', displayName: null, provider: 'ollama', model: 'm', instructions: null, tools, group: null, isDefault: false,
})

const seal = portsAnswering((req) => (req.path === '/api/tools' ? { status: 200, body: [{ name: 'FILE_READ' }, { name: 'SHELL_EXEC' }] } : null))

it("marks allowed tools that aren't in Seal's list", async () => {
  render(<PortsProvider ports={seal.ports}><AgentDetails agent={agent(['FILE_READ', 'SKILL_LOAD'])} /></PortsProvider>)
  expect(await screen.findByText(/Not in Seal's list of tools: SKILL_LOAD\./)).toBeInTheDocument()
  expect(screen.getByText('SKILL_LOAD')).toHaveClass('warn')
  expect(screen.getByText('FILE_READ')).not.toHaveClass('warn')
})

it('asks for the list only when the agent names its tools', () => {
  const quiet = portsAnswering(() => null)
  render(<PortsProvider ports={quiet.ports}><AgentDetails agent={agent('all')} /></PortsProvider>)
  expect(screen.getByText('All tools')).toBeInTheDocument()
  expect(quiet.seen).toEqual([])
})
