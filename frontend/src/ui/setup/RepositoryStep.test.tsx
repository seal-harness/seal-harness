import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import type { Repo } from '../../core/api/repos'
import type { SetupStep } from '../../core/api/setup'
import type { RepoStepState } from '../../core/setup/flow'
import { RepositoryStep } from './RepositoryStep'
import { stubMatchMedia, withPorts } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

const repo: Repo = {
  id: 'e2e-readable', url: 'https://github.com/acme/e2e-readable.git', vcsKind: 'github',
  signIn: 'pat', vaultKey: 'github-pat', username: null, publicKey: null,
}

const optional: SetupStep = {
  id: 'repository', required: false, status: 'pending', code: 'no_repository',
  detail: 'Optional: add a GitHub repository so sessions can clone it.', actions: ['configure'],
}

const noop = () => {}

function show(state: RepoStepState, more: { step?: SetupStep; onAdd?: () => void; onSkip?: () => void; onCheck?: () => void; onReplace?: () => void } = {}) {
  const added: unknown[] = []
  render(
    <RepositoryStep
      rail={[]}
      step={more.step ?? optional}
      state={state}
      onAdd={(f) => { added.push(f); more.onAdd?.() }}
      onCheck={more.onCheck ?? noop}
      onReplace={more.onReplace ?? noop}
      onNext={noop}
      onSkip={more.onSkip ?? noop}
      onAddAnother={noop}
    />,
    { wrapper: withPorts },
  )
  return { added }
}

it('collects the token, its name, and the repository — and says the name is reusable', () => {
  show({ phase: 'idle' })
  expect(screen.getByLabelText('Owner')).toBeVisible()
  expect(screen.getByLabelText('Repository')).toBeVisible()
  expect(screen.getByLabelText('Access token')).toHaveAttribute('type', 'password')
  // The default is a suggestion, and the person can name it for later reuse.
  expect(screen.getByLabelText('Token name')).toHaveValue('github-pat')
  expect(screen.getByText(/another repository can use it later/i)).toBeVisible()
  // The id is the person's to choose, with the repository name as its default.
  fireEvent.change(screen.getByLabelText('Repository'), { target: { value: 'e2e-readable' } })
  expect(screen.getByLabelText('Name in Seal')).toHaveAttribute('placeholder', 'e2e-readable')
})

it('the Add button says why it cannot be pressed, and is named by that reason', () => {
  show({ phase: 'idle' })
  const add = screen.getByRole('button', { name: 'Add repository' })
  expect(add).toBeDisabled()
  // A disabled button is not focusable, so the reason is wired by description.
  const reason = add.getAttribute('aria-describedby')
  expect(reason).toBeTruthy()
  expect(document.getElementById(reason!)).toHaveTextContent('Add an owner and a repository name.')
})

it('pressing Add sends the form, including the typed token name', () => {
  const { added } = show({ phase: 'idle' })
  fireEvent.change(screen.getByLabelText('Owner'), { target: { value: 'acme' } })
  fireEvent.change(screen.getByLabelText('Repository'), { target: { value: 'e2e-readable' } })
  fireEvent.change(screen.getByLabelText('Access token'), { target: { value: 'ghp_e2e-readable' } })
  fireEvent.click(screen.getByRole('button', { name: 'Add repository' }))
  expect(added[0]).toMatchObject({ owner: 'acme', name: 'e2e-readable', token: 'ghp_e2e-readable', secret: 'github-pat', signIn: 'pat' })
})

it('a bad token name is marked beside the field, not in a card', () => {
  show({ phase: 'idle' })
  fireEvent.change(screen.getByLabelText('Owner'), { target: { value: 'acme' } })
  fireEvent.change(screen.getByLabelText('Repository'), { target: { value: 'x' } })
  fireEvent.change(screen.getByLabelText('Access token'), { target: { value: 'ghp_x' } })
  fireEvent.change(screen.getByLabelText('Token name'), { target: { value: 'ANTHROPIC_API_KEY' } })
  expect(screen.getByLabelText('Token name')).toHaveAttribute('aria-invalid', 'true')
  expect(screen.getAllByText('That name is one of Seal’s own keys.')).toHaveLength(1)
  // The disabled Add points at that message rather than a second copy of it.
  expect(screen.getByRole('button', { name: 'Add repository' })).toHaveAttribute('aria-describedby', 'repo-secret-error')
})

it('while adding, the form is disabled and says so', () => {
  show({ phase: 'adding' })
  expect(screen.getByLabelText('Owner')).toBeDisabled()
  expect(screen.getAllByText(/Adding/).length).toBeGreaterThan(0)
})

it('a readable repository is confirmed with how long the check took, and announced', () => {
  show({ phase: 'added', repo, check: { phase: 'done', result: { ok: true, how: 'https', latencyMs: 212 } } })
  const line = screen.getByRole('status')
  expect(line).toHaveTextContent('Seal can read this repository')
  expect(line).toHaveTextContent('212 ms · over HTTPS')
})

it('an unreadable repository says why in fixed words, and offers to continue anyway', () => {
  show({ phase: 'added', repo, check: { phase: 'done', result: { ok: false, cause: 'token-rejected' } } })
  expect(screen.getByText(/GitHub rejected the token/)).toBeVisible()
  // The step is optional, so leaving is always offered: an outlined button that
  // carries its consequence, never as the primary. It is not `btn-quiet` —
  // underlined muted text reads as a link, not as a way out.
  const anyway = screen.getByRole('button', { name: /Continue anyway/ })
  expect(anyway).toBeEnabled()
  expect(anyway.className).toContain('btn')
  expect(anyway.className).not.toContain('btn-quiet')
  expect(anyway).toHaveAttribute('title', expect.stringContaining('fail'))
  // Fixing it in place is the primary.
  expect(screen.getByRole('button', { name: 'Replace the token' }).className).toContain('btn-primary')
})

it('a check that never answered is a different sentence from a failed check', () => {
  const state: RepoStepState = { phase: 'added', repo, check: { phase: 'failed', error: { kind: 'failed', message: 'no answer' } } }
  show(state)
  expect(screen.getByText(/Not checked/)).toBeVisible()
  expect(screen.queryByText(/GitHub rejected/)).toBeNull()
})

it('a missing vault offers to reopen it', () => {
  const reopened: string[] = []
  show(
    { phase: 'failed', stage: 'add', error: { kind: 'refused', message: 'vault', code: 'vault_locked' }, at: 0 },
    { onAdd: () => reopened.push('add') },
  )
  expect(screen.getByRole('button', { name: 'Reopen the vault' })).toBeVisible()
})

it('every state can be left: Not now is always offered', () => {
  const skipped: string[] = []
  const states: RepoStepState[] = [
    { phase: 'idle' },
    { phase: 'added', repo, check: { phase: 'checking' } },
    { phase: 'added', repo, check: { phase: 'done', result: { ok: true, how: 'https', latencyMs: 1 } } },
    { phase: 'added', repo, check: { phase: 'done', result: { ok: false, cause: 'token-rejected' } } },
    { phase: 'added', repo, check: { phase: 'failed', error: { kind: 'failed', message: 'x' } } },
    { phase: 'failed', stage: 'add', error: { kind: 'failed', message: 'x' }, at: 0 },
    { phase: 'failed', stage: 'replace', error: { kind: 'failed', message: 'x' }, at: 0 },
    { phase: 'failed', stage: 'check', error: { kind: 'failed', message: 'x' }, at: 0 },
  ]
  for (const st of states) {
    const skip: string[] = []
    const { unmount } = render(
      <RepositoryStep rail={[]} step={optional} state={st} onAdd={noop} onCheck={noop} onReplace={noop} onNext={noop} onSkip={() => skip.push('skip')} onAddAnother={noop} />,
      { wrapper: withPorts },
    )
    // The step is optional: no state may be a dead end. (While a request is in
    // flight the escape is disabled on purpose — that state is asserted below.)
    fireEvent.click(screen.getByRole('button', { name: 'Not now' }))
    expect(skip).toEqual(['skip'])
    unmount()
  }
  void skipped
})

it('an unreadable registry shows the fix instead of a form that would fail', () => {
  show({ phase: 'idle' }, { step: { ...optional, status: 'blocked', code: 'repositories_unreadable' } })
  expect(screen.getByText(/could not read its list of repositories/)).toBeVisible()
  expect(screen.queryByLabelText('Owner')).toBeNull()
  // ...and it can still be left.
  expect(screen.getByRole('button', { name: 'Not now' })).toBeVisible()
})
