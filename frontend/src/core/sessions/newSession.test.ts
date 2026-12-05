import { createFakePorts } from '../connection/fakePorts'
import { createNewSession, emptyNewSession } from './newSession'
import { SUGGEST_DEBOUNCE_MS } from './suggestions'

/**
 * The New session page's own state lives here rather than in the page, so that
 * leaving the page for another tab and coming back finds the form as it was.
 * The page is unmounted on every route change; anything held in `useState`
 * there is lost. These tests pin what survives and what deliberately does not.
 */

const settle = async () => { for (let i = 0; i < 12; i += 1) await Promise.resolve() }

describe('the new-session form, kept outside the page', () => {
  it('starts as a first visit does: no repository, Seal\'s default agent, nothing guessed', () => {
    const { form } = createNewSession(createFakePorts().ports)
    expect(form.get()).toEqual(emptyNewSession)
    expect(form.get().frontMatter).toBe(true)
  })

  it('a field set by hand is remembered, and marked as the person\'s so no guess may change it', () => {
    const { form } = createNewSession(createFakePorts().ports)
    form.setRepo('https://github.com/acme/widgets')
    form.setAgent('coder')
    form.setModel({ provider: 'anthropic', model: 'claude-sonnet-4' })
    form.setMachine('build-box')
    form.setBranch('main')
    expect(form.get().repo).toBe('https://github.com/acme/widgets')
    expect(form.get().agentId).toBe('coder')
    expect(form.get().model).toEqual({ provider: 'anthropic', model: 'claude-sonnet-4' })
    expect(form.get().machine).toBe('build-box')
    expect(form.get().branch).toBe('main')
    expect(form.get().touched).toEqual({ repo: true, agent: true, model: true, machine: true })
  })

  it('"None" is a hand-set agent state too, so a guess cannot undo it', () => {
    const { form } = createNewSession(createFakePorts().ports)
    form.setNoAgent(true)
    expect(form.get().noAgent).toBe(true)
    expect(form.get().touched.agent).toBe(true)
  })

  it('a value a guess filled is written without claiming the person chose it', () => {
    // Otherwise the first guess would freeze the field, and no later message could
    // ever correct it: the page would look hand-set when nobody touched it.
    const { form } = createNewSession(createFakePorts().ports)
    form.put({ repo: 'https://github.com/acme/widgets', machine: 'build-box' })
    expect(form.get().repo).toBe('https://github.com/acme/widgets')
    expect(form.get().touched).toEqual({})
  })

  it('writes only the fields it is given, so a guess never blanks the rest of the form', () => {
    const { form } = createNewSession(createFakePorts().ports)
    form.setFrontMatter(false)
    form.setBranch('release')
    form.put({ repo: 'https://github.com/acme/widgets' })
    expect(form.get().branch).toBe('release')
    expect(form.get().frontMatter).toBe(false)
  })

  it('republishes an unchanged set of guessed fields once only, so a merge cannot loop', () => {
    // The page merges an answer into the form on every render of that answer. If
    // setting the same marks published a new array each time, the merge effect
    // would see a change, merge again, and spin.
    const { form } = createNewSession(createFakePorts().ports)
    let heard = 0
    form.subscribe(() => { heard += 1 })
    form.setGuessed(['repo', 'model'])
    expect(heard).toBe(1)
    form.setGuessed(['model', 'repo'])
    expect(heard).toBe(1)
    form.setGuessed(['repo'])
    expect(heard).toBe(2)
  })

  it('reset() starts over: no values, nothing hand-set, and the remembered choices are restored again', () => {
    const { form } = createNewSession(createFakePorts().ports)
    form.setRepo('https://github.com/acme/widgets')
    form.setGuessed(['repo'])
    form.setAnnounce('Repository guessed.')
    form.setRestored()
    form.reset()
    expect(form.get()).toEqual({ ...emptyNewSession, generation: 1 })
  })

  it('reset() bumps the generation, so the page restores the remembered choices again', () => {
    // `restored` alone would stay true for the app's lifetime and the next visit
    // to New session would never re-read what the last session was started with.
    const { form } = createNewSession(createFakePorts().ports)
    form.setRestored()
    form.reset()
    expect(form.get().restored).toBe(false)
    expect(form.get().generation).toBe(1)
  })
})

describe('the suggestion store, kept outside the page', () => {
  it('does not ask again for a message it has already answered', async () => {
    // Coming back to New session re-renders the page, whose ask effect runs once
    // more. The message has not changed, so Seal must not be asked a second time:
    // that is the "the suggest model has to run again" the operator reported.
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: { suggestions: { repo: { value: 'acme/widgets', probability: 0.9 } }, skipped: {} } }))
    const { suggestions, enableSuggest } = createNewSession(f.ports)
    enableSuggest(true)
    const ask = { message: 'add a retry to the cron parser', open: ['repo'] as const, known: {} }
    suggestions.ask(ask)
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(f.requests).toHaveLength(1)
    // The page unmounts and mounts again, and asks about the same message.
    suggestions.ask(ask)
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(f.requests).toHaveLength(1)
    expect(suggestions.get().suggestions.repo?.value).toBe('acme/widgets')
  })

  it('asks again once the message changes', async () => {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: { suggestions: {}, skipped: {} } }))
    const { suggestions, enableSuggest } = createNewSession(f.ports)
    enableSuggest(true)
    suggestions.ask({ message: 'add a retry to the cron parser', open: ['repo'] as const, known: {} })
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    suggestions.ask({ message: 'add a retry to the cron parser and test it', open: ['repo'] as const, known: {} })
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(f.requests).toHaveLength(2)
  })

  it('asks again after reset(), so the next session is suggested for from scratch', async () => {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: { suggestions: {}, skipped: {} } }))
    const { suggestions, enableSuggest } = createNewSession(f.ports)
    enableSuggest(true)
    const ask = { message: 'add a retry to the cron parser', open: ['repo'] as const, known: {} }
    suggestions.ask(ask)
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    suggestions.reset()
    suggestions.ask(ask)
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(f.requests).toHaveLength(2)
  })

  it('reads the feature flag at ask time, through the same store the page hands the server\'s answer to', async () => {
    const f = createFakePorts()
    f.answerHttp(() => ({ status: 200, body: { suggestions: {}, skipped: {} } }))
    const session = createNewSession(f.ports)
    const ask = { message: 'add a retry to the cron parser', open: ['repo'] as const, known: {} }
    session.suggestions.ask(ask)
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(f.requests).toHaveLength(0)
    session.enableSuggest(true)
    session.suggestions.ask(ask)
    f.advance(SUGGEST_DEBOUNCE_MS)
    await settle()
    expect(f.requests).toHaveLength(1)
  })
})
