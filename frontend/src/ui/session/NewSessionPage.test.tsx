import { act, fireEvent, render, screen, waitFor } from '@testing-library/react'
import type { ConnState } from '../../core/connection/socket'
import { createDrafts } from '../../core/drafts/drafts'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { LiveProvider } from '../bind/live'
import { PortsProvider } from '../bind/core'
import { HealthProvider } from '../health/context'
import { AccessProvider } from '../shell/access'
import { NewSessionPage } from './NewSessionPage'

/**
 * The page's harness: fake ports drive every request, `LiveProvider` carries the
 * advertised feature list (in a production build `gatewayFeatures` is a
 * compile-time constant, so "off" is only reachable by stubbing it here), and the
 * fake clock is moved by hand so the settle delay is deterministic.
 */
function show({ features = ['suggest'], greetLater = false, answer }: {
  features?: string[]
  /** Start with the server's feature list unset, then announce it: this is what a
   *  real page sees, because the socket's hello arrives after the first render. */
  greetLater?: boolean
  answer?: (message: string) => unknown
} = {}) {
  const f = createFakePorts()
  f.answerHttp((req) => {
    if (req.path === '/api/agents') return { status: 200, body: [] }
    if (req.path === '/api/providers') {
      return { status: 200, body: [{ name: 'anthropic', isDefault: true, hasKey: true }] }
    }
    if (req.path === '/api/providers/models') {
      return { status: 200, body: { providers: [{ name: 'anthropic', models: ['claude-sonnet-4'] }] } }
    }
    if (req.path === '/api/machines') {
      return {
        status: 200,
        body: {
          machines: [
            {
              name: 'local', host: null, user: null, port: null, workspace: null,
              is_default: true, is_local: true, selectable: true, reason: null, summary: 'this machine',
            },
            {
              name: 'build-box', host: 'build.example', user: 'zoe', port: 22, workspace: '/w',
              is_default: false, is_local: false, selectable: true, reason: null, summary: 'build.example · zoe',
            },
          ],
          rejected: [],
          default: 'local',
          warnings: [],
        },
      }
    }
    if (req.path === '/api/repos') return { status: 200, body: [] }
    if (req.path === '/api/ui/state') {
      return { status: 200, body: { last_options: null, custom_models: [], repo_history: [] } }
    }
    if (req.path === '/api/sessions/suggest') {
      const body = req.body as { message?: string } | undefined
      return { status: 200, body: answer?.(body?.message ?? '') ?? {} }
    }
    return { status: 200, body: {} }
  })
  const featuresStore = createStore<readonly string[] | null>(greetLater ? null : features)
  const live = {
    state: createStore<ConnState>({ s: 'live' }),
    catchingUp: createStore(false),
    onFrame: () => () => {},
    features: featuresStore,
  } as unknown as LiveConnection
  const drafts = createDrafts(f.ports.tabStore)
  /** The page as the router mounts it: a route change unmounts it outright. */
  const page = () => (
    <PortsProvider ports={f.ports}>
      <LiveProvider live={live}>
        <HealthProvider store={createStore(null)}>
          <AccessProvider value={{ open: false, signOut: null }}>
            <NewSessionPage drafts={drafts} first={false} />
          </AccessProvider>
        </HealthProvider>
      </LiveProvider>
    </PortsProvider>
  )
  const view = render(page())
  /** Type a message, then let the settle window pass and the answer arrive. */
  const typeAndSettle = async (text: string) => {
    fireEvent.change(screen.getByLabelText('First message to the agent'), { target: { value: text } })
    await act(async () => {
      f.advance(1000)
      for (let i = 0; i < 12; i += 1) await Promise.resolve()
    })
  }
  /** The server's hello arrives, naming the features it offers. */
  const greet = () => { featuresStore.set(features) }
  /** Leave for another tab and come back: React unmounts and remounts the page. */
  const visitAgain = () => { view.unmount(); return render(page()) }
  const asks = () => f.requests.filter((r) => r.path === '/api/sessions/suggest').length
  /** Let the settle window pass with no typing, as it does on a page that just mounted. */
  const waitOutTheWindow = async () => {
    await act(async () => {
      f.advance(1000)
      for (let i = 0; i < 12; i += 1) await Promise.resolve()
    })
  }
  return { f, view, drafts, typeAndSettle, greet, visitAgain, asks, waitOutTheWindow }
}

it('fills the fields the message and the history support, and marks them as guessed', async () => {
  const { typeAndSettle } = show({
    answer: () => ({
      suggestions: {
        repo: { value: 'https://github.com/acme/widgets', probability: 0.9 },
        agent: { value: 'coder', probability: 0.9 },
        model: { value: 'anthropic::claude-sonnet-4', probability: 0.9 },
      },
      skipped: {},
    }),
  })
  await typeAndSettle('add a retry to the cron parser and cover it with tests')
  // The repository field holds the guess...
  expect(await screen.findByDisplayValue('https://github.com/acme/widgets')).toBeInTheDocument()
  // ...and every filled field says so in plain text, not colour alone.
  expect(screen.getAllByText('guessed').length).toBeGreaterThan(0)
  expect(screen.getByRole('button', { name: 'Clear the guessed repository' })).toBeInTheDocument()
})

it('says nothing at all when no decision model is configured', async () => {
  const { typeAndSettle } = show({ answer: () => ({ suggestions: {}, skipped: {}, why: 'not-configured' }) })
  await typeAndSettle('add a retry to the cron parser and cover it with tests')
  // The marker is in the DOM while the feature is on and hidden while unmarked, so
  // "marked" is a class, not presence. What must be absent is any marking: no
  // visible guessmark, no summary row, no clear button.
  expect(document.querySelector('.guessmark.guessed')).toBeNull()
  expect(screen.queryByText(/Guessed from your message/)).toBeNull()
  expect(screen.queryByRole('button', { name: /^Clear the guessed/ })).toBeNull()
})

it('clears one guess back to the remembered value and announces it', async () => {
  const { typeAndSettle } = show({
    answer: () => ({ suggestions: { repo: { value: 'https://github.com/acme/widgets', probability: 0.9 } }, skipped: {} }),
  })
  await typeAndSettle('add a retry to the cron parser and cover it with tests')
  fireEvent.click(await screen.findByRole('button', { name: 'Clear the guessed repository' }))
  // Clearing restores the remembered value (amendment A3) -- here there is none --
  // and speaks once, naming what it took back.
  await waitFor(() => expect(screen.getByText(/Cleared the guessed repo\./)).toBeInTheDocument())
  expect(screen.queryByDisplayValue('https://github.com/acme/widgets')).toBeNull()
})

it('the clear button is never inside a label, so it cannot activate the control beside it', async () => {
  const { typeAndSettle } = show({
    answer: () => ({ suggestions: { repo: { value: 'https://github.com/acme/widgets', probability: 0.9 } }, skipped: {} }),
  })
  await typeAndSettle('add a retry to the cron parser and cover it with tests')
  const clear = await screen.findByRole('button', { name: 'Clear the guessed repository' })
  expect(clear.closest('label')).toBeNull()
})

it('with the feature off, fills nothing and renders no marking element at all', async () => {
  const { typeAndSettle } = show({
    features: [],
    answer: () => ({ suggestions: { repo: { value: 'https://github.com/acme/widgets', probability: 0.9 } }, skipped: {} }),
  })
  await typeAndSettle('add a retry to the cron parser and cover it with tests')
  // With the flag off the page is byte-identical to before the feature: not even
  // the (hidden) marker slot exists.
  expect(document.querySelector('.guessmark')).toBeNull()
  expect(document.querySelector('.guessrow')).toBeNull()
  expect(screen.queryByText(/Guessed from your message/)).toBeNull()
  expect(screen.queryByDisplayValue('https://github.com/acme/widgets')).toBeNull()
})

it('a hand-changed field is left alone by a later answer', async () => {
  const { typeAndSettle } = show({
    answer: () => ({ suggestions: { repo: { value: 'https://github.com/acme/widgets', probability: 0.9 } }, skipped: {} }),
  })
  const box = screen.getByLabelText('Repository')
  fireEvent.change(box, { target: { value: 'https://github.com/me/mine' } })
  await typeAndSettle('add a retry to the cron parser and cover it with tests')
  expect(box).toHaveValue('https://github.com/me/mine')
  expect(screen.queryByDisplayValue('https://github.com/acme/widgets')).toBeNull()
})

it('never answers for a message too short to be a task, so nothing is asked', async () => {
  const { f, typeAndSettle } = show({ answer: () => ({ suggestions: {}, skipped: {} }) })
  await typeAndSettle('fix build')
  expect(f.requests.filter((r) => r.path === '/api/sessions/suggest')).toHaveLength(0)
})

it('asks once the server greets, even though the page rendered before the hello arrived', async () => {
  // The real page renders before the socket's hello, so `useFeature('suggest')` is
  // false on the first render. If the store captured that, the feature would ask
  // nothing, ever -- which is exactly what happened in a real build.
  const { typeAndSettle, greet, asks } = show({
    greetLater: true,
    answer: () => ({ suggestions: { repo: { value: 'https://github.com/acme/widgets', probability: 0.9 } }, skipped: {} }),
  })
  greet()
  await typeAndSettle('add a retry to the cron parser and cover it with tests')
  expect(asks()).toBe(1)
  expect(await screen.findByDisplayValue('https://github.com/acme/widgets')).toBeInTheDocument()
})

/**
 * The page is unmounted whenever the person looks at another tab, so the form it
 * shows cannot be `useState` inside it. These pin the two things the operator
 * saw go wrong: the guessed repository went away, and the decision model ran
 * again to put it back.
 */
describe('leaving New session for another tab and coming back', () => {
  it('keeps the guessed repository, and does not ask the decision model a second time', async () => {
    const { typeAndSettle, visitAgain, asks, waitOutTheWindow } = show({
      answer: () => ({ suggestions: { repo: { value: 'https://github.com/acme/widgets', probability: 0.9 } }, skipped: {} }),
    })
    await typeAndSettle('add a retry to the cron parser and cover it with tests')
    expect(await screen.findByDisplayValue('https://github.com/acme/widgets')).toBeInTheDocument()
    expect(asks()).toBe(1)

    visitAgain()
    expect(await screen.findByDisplayValue('https://github.com/acme/widgets')).toBeInTheDocument()
    // Still marked, so it is still honest about where it came from and still clearable.
    expect(screen.getByRole('button', { name: 'Clear the guessed repository' })).toBeInTheDocument()
    await waitOutTheWindow()
    // The answer stood, so the question was not put to the model again.
    expect(asks()).toBe(1)
  })

  it('keeps a hand-set field, the front-matter switch and the branch, with their hand-set marks', async () => {
    // A hand-set field stays the person's own across the visit: were the mark lost,
    // the next proposal would silently overwrite a deliberate choice.
    const { visitAgain } = show({
      answer: () => ({ suggestions: { repo: { value: 'https://github.com/acme/widgets', probability: 0.9 } }, skipped: {} }),
    })
    fireEvent.change(screen.getByLabelText('Repository'), { target: { value: 'https://github.com/me/mine' } })
    // Once a repository is set the toggle names the repository's agent, so that
    // is the label to reach for here.
    fireEvent.click(screen.getByLabelText("Add Seal's guidance to the repository's agent"))
    const branch = await screen.findByLabelText('Branch')
    fireEvent.change(branch, { target: { value: 'release/2' } })
    visitAgain()

    expect(screen.getByLabelText('Repository')).toHaveValue('https://github.com/me/mine')
    expect(screen.getByLabelText("Add Seal's guidance to the repository's agent")).not.toBeChecked()
    expect(await screen.findByLabelText('Branch')).toHaveValue('release/2')
  })

  it('keeps the guessed machine and its marking', async () => {
    const { typeAndSettle, visitAgain } = show({
      answer: () => ({ suggestions: { machine: { value: 'build-box', probability: 0.9 } }, skipped: {} }),
    })
    await typeAndSettle('add a retry to the cron parser and cover it with tests')
    // The picker appears only once Seal has listed the machines.
    expect(await screen.findByLabelText('Machine')).toHaveValue('build-box')
    visitAgain()
    expect(await screen.findByLabelText('Machine')).toHaveValue('build-box')
    expect(screen.getByRole('button', { name: 'Clear the guessed machine' })).toBeInTheDocument()
  })

  it('shows no marking at all when nothing was guessed, which is the state a first visit is in', async () => {
    const { visitAgain } = show({ answer: () => ({ suggestions: {}, skipped: {} }) })
    visitAgain()
    expect(document.querySelector('.guessmark.guessed')).toBeNull()
    expect(screen.queryByText(/Guessed from your message/)).toBeNull()
  })
})
