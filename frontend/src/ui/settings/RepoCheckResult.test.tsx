import { render, screen } from '@testing-library/react'
import type { Repo } from '../../core/api/repos'
import { RepoCheckResult } from './RepoCheckResult'

const docs: Repo = { id: 'docs', url: 'https://github.com/acme/docs.git', vcsKind: 'github', signIn: 'pat', vaultKey: 'seal-pat-docs', username: null, publicKey: null }

it('while it runs it says only that it is checking', () => {
  render(<RepoCheckResult repo={docs} state={{ phase: 'checking' }} />)
  expect(document.body).toHaveTextContent('Checking access…')
  expect(document.body).not.toHaveTextContent(/can read|could not/i)
})

it('a pass says Seal can read the repository, with the time and the way', () => {
  render(<RepoCheckResult repo={docs} state={{ phase: 'done', result: { ok: true, how: 'https', latencyMs: 120 } }} />)
  expect(screen.getByText('Seal can read this repository')).toBeVisible()
  expect(document.body).toHaveTextContent('120 ms · over HTTPS')
})

it('a failure gives the fixed sentence for its cause, with the owner and name Seal has', () => {
  render(<RepoCheckResult repo={docs} state={{ phase: 'done', result: { ok: false, cause: 'not-found' } }} />)
  expect(document.body).toHaveTextContent('Seal could not read this repository: GitHub shows no repository acme/docs to this token.')
})

it('a check that could not run says it was not checked, never that it can read', () => {
  render(<RepoCheckResult repo={docs} state={{ phase: 'failed', error: { kind: 'failed', status: 500, message: 'vault locked — run /vault unlock', code: 'vault_locked' } }} />)
  expect(document.body).toHaveTextContent('Not checked: the vault is locked')
  expect(document.body).not.toHaveTextContent(/can read/i)
})

it('nothing is shown before any check', () => {
  const { container } = render(<RepoCheckResult repo={docs} state={undefined} />)
  expect(container).toBeEmptyDOMElement()
})
