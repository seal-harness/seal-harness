import { fireEvent, render, screen } from '@testing-library/react'
import type { Repo } from '../../core/api/repos'
import { createFakePorts } from '../../core/connection/fakePorts'
import type { HttpRequest } from '../../core/ports'
import { createReposPage } from '../../core/settings/repos'
import { PortsProvider } from '../bind/core'
import { RepositoryEditor } from './RepositoryEditor'

const docs: Repo = { id: 'docs', url: 'https://github.com/acme/docs.git', vcsKind: 'github', signIn: 'pat', vaultKey: 'seal-pat-docs', username: null, publicKey: null }
const keyed: Repo = { id: 'tools', url: 'git@github.com:acme/tools.git', vcsKind: 'github', signIn: 'deploy_key', vaultKey: 'seal-deploy_key-tools', username: null, publicKey: 'ssh-ed25519 AAAA' }

function setup(r: Repo) {
  const fake = createFakePorts()
  fake.ports.http = (req: HttpRequest) => {
    fake.requests.push(req)
    if (req.path.endsWith('/check')) return Promise.resolve({ status: 200, body: { ok: true, how: 'https', latencyMs: 80 } })
    return Promise.resolve({ status: 200, body: req.path === '/api/repos' ? [] : { status: 'ok' } })
  }
  const page = createReposPage(fake.ports)
  render(<PortsProvider ports={fake.ports}><RepositoryEditor repo={r} page={page} onTyped={() => {}} /></PortsProvider>)
  return fake
}

it('Test access checks the saved token and shows what it found', async () => {
  const fake = setup(docs)
  fireEvent.click(screen.getByRole('button', { name: 'Test access' }))
  expect(await screen.findByText('Seal can read this repository')).toBeVisible()
  expect(fake.requests.filter((q) => q.path === '/api/repos/docs/check')).toHaveLength(1)
})

it('Test access waits while a new token is typed, and says why', () => {
  setup(docs)
  fireEvent.change(screen.getByLabelText('New access token'), { target: { value: 'ghp_new' } })
  const button = screen.getByRole('button', { name: 'Test access' })
  expect(button).toBeDisabled()
  expect(button).toHaveAccessibleDescription('Test access uses the saved token. Save the new token first.')
})

it('a deploy key offers Test access on its public-key card, to press once the key is on GitHub', () => {
  setup(keyed)
  expect(screen.getByRole('button', { name: 'Test access' })).toBeEnabled()
  expect(document.body).toHaveTextContent('After adding the key on GitHub, press Test access.')
})
