/**
 * One rule, no exemptions: every button in the setup wizard is the same size —
 * 44px, `.btn`. `.btn-sm` (32px) is not used anywhere under `ui/setup/`, because
 * a 32px button beside a 44px field is the defect this rule exists to remove,
 * and a row that is "all small" only hides it.
 *
 * A skip or an exit is never `.btn-quiet`: underlined muted text reads as a
 * link, not as a way out. That is the other half of the reported problem — the
 * repository step's "Not now" was `btn-quiet` and pushed to the far right, so a
 * person did not see that the step was optional.
 *
 * This test compares **class names**, not rendered heights: it runs in jsdom,
 * which has no stylesheet. The heights themselves are measured in
 * `buttons.browser.test.tsx`, because asserting them here would compare
 * `0 === 0` and pass while the defect shipped.
 *
 * The state list below is the point of the test: a button that only renders in
 * one branch (a paste field, a confirm notice) is exactly what a class sweep
 * misses, so every page is rendered in every state it has.
 */
import { cleanup, render, screen } from '@testing-library/react'
import type { Repo } from '../../core/api/repos'
import type { AuthStatus } from '../../core/api/auth'
import type { PasskeySupport } from '../../core/auth/gate'
import type { ProviderCard, SetupStep, SetupState } from '../../core/api/setup'
import type { RepoStepState } from '../../core/setup/flow'
import type { Resource } from '../../core/resources/resource'
import { DoneStep } from './DoneStep'
import { PasskeyStep } from './PasskeyStep'
import { ProviderStep } from './ProviderStep'
import { RepositoryStep } from './RepositoryStep'
import { SignIn } from './SignIn'
import { Unreachable } from './Unreachable'
import { VaultStep } from './VaultStep'
import { stubMatchMedia, withPorts } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

const noop = () => {}

/** The rule, as one predicate over a rendered page. */
function violations(label: string): string[] {
  const bad: string[] = []
  const described = (el: Element) => {
    const text = (el.textContent ?? '').replace(/\s+/g, ' ').trim().slice(0, 40)
    return `${label}: ${JSON.stringify(text)} [${el.className}]`
  }
  for (const el of Array.from(document.querySelectorAll('.onb-main button, .seal-app button'))) {
    const cls = el.getAttribute('class') ?? ''
    if (cls.split(/\s+/).includes('btn-sm')) bad.push(`btn-sm ${described(el)}`)
    // A skip or an exit, by the words it uses.
    if (/\b(not now|continue without|go back|continue anyway|use a different link|add this device)/i.test(el.textContent ?? '')
      && cls.split(/\s+/).includes('btn-quiet')) bad.push(`btn-quiet exit ${described(el)}`)
  }
  return bad
}

function check(label: string, ui: React.ReactElement): void {
  const { unmount } = render(ui, { wrapper: withPorts })
  const bad = violations(label)
  unmount()
  expect(bad).toEqual([])
}

// ---------- the pieces every page needs ----------

const repo: Repo = {
  id: 'e2e-readable', url: 'https://github.com/acme/e2e-readable.git', vcsKind: 'github',
  signIn: 'pat', vaultKey: 'github-pat', username: null, publicKey: null,
}
const repoStep: SetupStep = {
  id: 'repository', required: false, status: 'pending', code: 'no_repository',
  detail: 'Optional: add a GitHub repository so sessions can clone it.', actions: ['configure'],
}
const unreadableStep: SetupStep = {
  id: 'repository', required: false, status: 'blocked', code: 'repositories_unreadable',
  detail: 'Seal could not read its list of repositories.', actions: ['recheck'],
}
const vaultStep = (status: 'pending' | 'ready' | 'blocked', actions: string[], code = ''): SetupStep =>
  ({ id: 'vault', required: true, status, code, detail: 'Key type: `x25519`.', actions })

const card = (p: Partial<ProviderCard> = {}): ProviderCard => ({
  id: 'ollama-cloud', label: 'Ollama Cloud', configured: false, isDefault: false, default_model: null,
  requires_base_url: false, requires_name: false, readiness: null, readiness_models: null, ...p,
})
const ollama: ProviderCard = card({ id: 'ollama', label: 'Ollama (local)', readiness: 'not-running' })

const status: AuthStatus = { state: 'passkey', authenticated: true, origin: 'https://seal.example.dev', rp_id: 'seal.example.dev' } as AuthStatus
const support = 'ok' as PasskeySupport

const setupData = (steps: SetupStep[]): SetupState => ({
  required_complete: false, steps, providers: [card()],
  machine_count: 0, reached_machines: 0, machines_unreadable: false,
  local_execution_recorded: false, allow_localhost: true, hardened_build: false,
})

// ---------- the repository step: all ten states ----------

it('the repository step keeps the rule in every state', () => {
  const states: [string, RepoStepState, SetupStep][] = [
    ['idle', { phase: 'idle' }, repoStep],
    ['adding', { phase: 'adding' }, repoStep],
    ['added+checking', { phase: 'added', repo, check: { phase: 'checking' } }, repoStep],
    ['added+ok', { phase: 'added', repo, check: { phase: 'done', result: { ok: true, cause: null, latencyMs: 5, how: 'https' } as never } }, repoStep],
    ['added+bad-check', { phase: 'added', repo, check: { phase: 'done', result: { ok: false, cause: 'token-rejected' } as never } }, repoStep],
    ['added+check-unanswered', { phase: 'added', repo, check: { phase: 'failed', error: { kind: 'refused', message: 'm', code: 'vault_locked' } as never } }, repoStep],
    ['failed add', { phase: 'failed', stage: 'add', error: { kind: 'refused', message: 'm', status: 500 } as never, at: 0 }, repoStep],
    ['failed replace', { phase: 'failed', stage: 'replace', error: { kind: 'refused', message: 'm', status: 500 } as never, at: 0 }, repoStep],
    ['failed check', { phase: 'failed', stage: 'check', error: { kind: 'refused', message: 'm', status: 500 } as never, at: 0 }, repoStep],
    ['unreadable list', { phase: 'idle' }, unreadableStep],
  ]
  for (const [label, state, step] of states) {
    check(`repository/${label}`, (
      <RepositoryStep rail={[]} step={step} state={state} onAdd={noop} onCheck={noop} onReplace={noop}
        onNext={noop} onSkip={noop} onAddAnother={noop} />
    ))
  }
})

// ---------- the vault step ----------

it('the vault step keeps the rule in every state', () => {
  const states: [string, SetupStep, string][] = [
    ['create', vaultStep('pending', ['create']), 'none'],
    ['resume', vaultStep('pending', ['resume']), 'none'],
    ['reopen', vaultStep('blocked', ['reopen'], 'vault_locked'), 'none'],
    ['needs attention', vaultStep('blocked', [], 'vault_unreadable'), 'none'],
    ['needs tool', vaultStep('pending', ['create']), 'needs-tool'],
    ['cannot open', vaultStep('blocked', ['reopen']), 'cannot-open'],
    ['needs terminal', vaultStep('pending', ['create']), 'needs-terminal'],
    ['no answer', vaultStep('pending', ['create']), 'no-answer'],
    ['other', vaultStep('pending', ['create']), 'other'],
    ['unknown', vaultStep('pending', ['create']), 'unknown'],
  ]
  const failure = (kind: string) => (kind === 'none' ? null : {
    kind, code: null, at: 0, message: 'm', request: 'POST /api/setup/vault',
  } as never)
  for (const [label, step, kind] of states) {
    check(`vault/${label}`, (
      <VaultStep rail={[]} step={step} busy={false} failure={failure(kind)}
        onCreate={noop} onReopen={noop} onReload={noop} onUseKey={noop} onStartOver={noop} />
    ))
  }
  check('vault/busy', (
    <VaultStep rail={[]} step={vaultStep('pending', ['create'])} busy failure={null}
      onCreate={noop} onReopen={noop} onReload={noop} onUseKey={noop} onStartOver={noop} />
  ))
})

// ---------- the passkey step: the branches a class sweep misses ----------

it('the passkey step keeps the rule in every state, including its paste and confirm branches', () => {
  const base = { mode: 'first' as const, status, support, address: 'https://seal.example.dev', needsLink: false,
    busy: null, failure: null, onRegister: noop, onWaive: noop, onCheckAgain: noop, onLeave: noop }
  const cases: [string, Record<string, unknown>][] = [
    ['first run', { needsLink: false }],
    ['enrolling', { needsLink: true }],
    ['needs link, field shown', { needsLink: true }],
    // The only state rendering LinkReceived's "Use a different link".
    ['link received', { hasLink: true, onUseLink: noop }],
    ['needs link, failures hidden', { needsLink: true, failure: { kind: 'link-refused', message: 'm' } }],
    ['add device', { mode: 'add' as const }],
    ['cancelled', { failure: { kind: 'cancelled', message: 'm' } }],
    ['sign in first', { failure: { kind: 'sign-in-first', message: 'm' } }],
    ['unknown failure', { failure: { kind: 'unknown', message: 'm' } }],
  ]
  for (const [label, props] of cases) check(`passkey/${label}`, <PasskeyStep {...base} {...props} />)
})

// ---------- sign in, unreachable, done ----------

it('the sign-in page keeps the rule', () => {
  check('sign in', (
    <SignIn status={status} support={support} address="https://seal.example.dev" busy={false} onSignIn={noop} onAddDevice={noop} failure={null} />
  ))
})

it('the unreachable page keeps the rule', () => {
  check('unreachable', <Unreachable host="gpu-box" lastTried={null} checking onRetry={noop} />)
})

it('the completion page keeps the rule, with and without a failing row', () => {
  const data = setupData([vaultStep('ready', []), { id: 'provider', required: true, status: 'ready', code: 'provider_ready', detail: 'x', actions: [] }])
  const props = {
    rail: [] as never[], data, isProtected: true, card: card({ configured: true, isDefault: true }),
    repos: { phase: 'ready', data: [repo] } as Resource<Repo[]>,
    onSend: async () => null, onOpen: noop, onCheckAgain: noop, onFixVault: noop, onFixProvider: noop, onFixRepo: noop, onFixMachines: noop,
  }
  check('done/all-ok', (
    <DoneStep {...props} connect={{ phase: 'connected', saved: true, models: 1, verified: true, latencyMs: 5, modelNames: [] }} />
  ))
  check('done/with a failing row', (
    <DoneStep {...props} connect={{ phase: 'test-failed', saved: true, cause: 'provider-unreachable', at: 0 }} />
  ))
  check('done/repo list unreadable', (
    <DoneStep {...props} connect={{ phase: 'connected', saved: true, models: 1, verified: true, latencyMs: 5, modelNames: [] }}
      repos={{ phase: 'failed', error: { kind: 'refused', message: 'm' } as never }} />
  ))
})

// ---------- the provider step as it is today (WU-2 extends this list) ----------

it('the provider step keeps the rule, including the blocked-Ollama branch', () => {
  const base = {
    rail: [], loading: false, skipFailure: null, state: { phase: 'idle' } as const, vaultReady: true,
    onSelect: noop, onConnect: noop, onTest: noop, onFinish: noop, onBack: noop, onReopen: noop, onToVault: noop,
    onCheckAgain: noop, onOtherAddress: noop, onSkip: noop,
  }
  check('provider/nothing chosen', <ProviderStep {...base} providers={[card()]} selected={null} />)
  check('provider/chosen', <ProviderStep {...base} providers={[card()]} selected="ollama-cloud" />)
  check('provider/chosen, no vault to go back to', <ProviderStep {...base} providers={[card()]} selected="ollama-cloud" vaultReady={false} />)
  check('provider/blocked ollama', <ProviderStep {...base} providers={[ollama]} selected="ollama" />)
  check('provider/no providers at all', <ProviderStep {...base} providers={[]} selected={null} />)
  // Every connect outcome on the merged page.
  const outcomes = [
    { phase: 'saving' }, { phase: 'testing', saved: false },
    { phase: 'connected', saved: true, models: 38, verified: true, latencyMs: 212, modelNames: [] },
    { phase: 'connected', saved: true, models: null, verified: false, latencyMs: null, modelNames: [] },
    { phase: 'test-failed', saved: true, cause: 'provider-key-rejected', at: 0 },
    { phase: 'test-failed', saved: true, cause: 'provider-timeout', at: 0 },
    { phase: 'test-failed', saved: true, cause: 'provider-rate-limited', at: 0 },
    { phase: 'test-failed', saved: true, cause: 'something-new', at: 0 },
    { phase: 'failed', saved: false, stage: 'save', error: { kind: 'refused', message: 'm', code: 'vault_locked' }, at: 0 },
    { phase: 'failed', saved: false, stage: 'save', error: { kind: 'refused', message: 'm', code: 'vault_not_open', state: 'missing' }, at: 0 },
    { phase: 'failed', saved: true, stage: 'default', error: { kind: 'refused', message: 'm', status: 500 }, at: 0 },
    { phase: 'failed', saved: true, stage: 'test', error: { kind: 'refused', message: 'm', status: 502 }, at: 0 },
  ] as const
  for (const state of outcomes) {
    check(`provider/${state.phase}${'stage' in state ? `/${state.stage}` : ''}`, (
      <ProviderStep {...base} state={state as never} providers={[card({ configured: true })]} selected="ollama-cloud" />
    ))
  }
})

// ---------- the skip itself ----------

it('Not now is never quiet, never small, and never underlined', () => {
  render(
    <RepositoryStep rail={[]} step={repoStep} state={{ phase: 'idle' }} onAdd={noop} onCheck={noop}
      onReplace={noop} onNext={noop} onSkip={noop} onAddAnother={noop} />,
    { wrapper: withPorts },
  )
  const skip = screen.getByRole('button', { name: 'Not now' })
  expect(skip.className.split(/\s+/)).toContain('btn')
  expect(skip.className).not.toContain('btn-quiet')
  expect(skip.className).not.toContain('push')
})

it('every repository state offers a way out', () => {
  const states: RepoStepState[] = [
    { phase: 'idle' },
    { phase: 'adding' },
    { phase: 'added', repo, check: { phase: 'checking' } },
    { phase: 'added', repo, check: { phase: 'done', result: { ok: true, cause: null, latencyMs: 5, how: 'https' } as never } },
    { phase: 'added', repo, check: { phase: 'done', result: { ok: false, cause: 'token-rejected' } as never } },
    { phase: 'added', repo, check: { phase: 'failed', error: { kind: 'refused', message: 'm' } as never } },
    { phase: 'failed', stage: 'add', error: { kind: 'refused', message: 'm' } as never, at: 0 },
    { phase: 'failed', stage: 'replace', error: { kind: 'refused', message: 'm' } as never, at: 0 },
    { phase: 'failed', stage: 'check', error: { kind: 'refused', message: 'm' } as never, at: 0 },
  ]
  for (const state of states) {
    const { unmount } = render(
      <RepositoryStep rail={[]} step={repoStep} state={state} onAdd={noop} onCheck={noop} onReplace={noop}
        onNext={noop} onSkip={noop} onAddAnother={noop} />,
      { wrapper: withPorts },
    )
    expect(screen.getByRole('button', { name: 'Not now' })).toBeInTheDocument()
    unmount()
  }
})
