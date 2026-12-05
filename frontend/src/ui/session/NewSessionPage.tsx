import { useEffect, useMemo, useRef, useState, type DragEvent } from 'react'
import { listAgents, type Agent } from '../../core/api/agents'
import { listMachines } from '../../core/api/machines'
import type { Result } from '../../core/api/client'
import { listProviders } from '../../core/api/providers'
import { listBranches, listRepos } from '../../core/api/repos'
import { addRepoHistory, addTypedModel, clearSessionAgent, getUiState, putLastOptions, setSealFrontMatter, setSessionPrompt, setupRepo } from '../../core/api/sessionSetup'
import { createSession, listProviderModels, sendMessage } from '../../core/api/sessions'
import { attachmentLimits } from '../../core/attachments/limits'
import { sendRefusalText, TRAY_BLOCK_TEXT } from '../../core/attachments/tray'
import { isCommand, type Drafts } from '../../core/drafts/drafts'
import { chosenMachine, machinePicker } from '../../core/machines/picker'
import { newSession } from '../../core/sessions/newSession'
import { createResource } from '../../core/resources/resource'
import { followChanges } from '../../core/settings/live'
import { NO_AGENT } from '../../core/sessions/agentName'
import { branchesFrom, createBranchLoader } from '../../core/sessions/branches'
import { defaultAgentId, modelOptions, startChoice, type ModelOption } from '../../core/sessions/choices'
import { defaultModelText, isTyped, restoredModel, usableProviders, type ModelFacts } from '../../core/sessions/modelBox'
import { branchProblem, repoProblem, type RepoFacts } from '../../core/sessions/repo'
import { agentFileFrom, needsSetup, PASTED_AGENT, prepareSession, setupFor, type AgentFile, type SetupApi } from '../../core/sessions/setup'
import { createStart, onMachine, type StartState } from '../../core/sessions/start'
import {
  clearGuess, mergeGuesses, openFields, worthAsking,
  type Baseline, type EffectiveCtx, type FormValues,
} from '../../core/sessions/suggest'
import type { FormPatch } from '../../core/sessions/newSession'
import type { Guessable } from '../../core/api/suggest'
import { usePorts, useStore } from '../bind/core'
import { useFeature, useLive } from '../bind/live'
import { AppLink } from '../kit/AppLink'
import { BranchBox } from '../kit/BranchBox'
import { ModelBox } from '../kit/ModelBox'
import { RepoBox } from '../kit/RepoBox'
import { navigate } from '../shell/router'
import { GuessAnnouncer, GuessMark, guessMarkId } from './GuessMark'
import { AttachButton, AttachedFiles, DropHint, useDropAndPaste, useTrayLimits } from './Attachments'

/** The draft of the first message lives beside the sessions' own drafts. */
export const NEW_SESSION_DRAFT = 'new-session'

/** The agent picker's value for "no agent at all"; no agent name has a colon. */
const NONE = ':none'

const Down = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M3 6 L8 11 L13 6" /></svg>
)
const BARE = { border: 0, background: 'transparent', color: 'inherit', font: 'inherit', padding: 0, appearance: 'none' } as const

/** A chip that can host a guess's marker. The marker may NOT go inside the
 *  `<label>` (a button in a label activates the labelled control), so the label
 *  moves inside a span and the marker sits beside it. */
function Picker({ label, value, onChange, options, mono, disabled, mark }: {
  label: string; value: string; onChange: (v: string) => void; options: { value: string; text: string }[]; mono?: boolean; disabled?: boolean; mark?: { marked: boolean; onClear: () => void }
}) {
  const id = mark && mark.marked ? guessMarkId(label.toLowerCase()) : undefined
  return (
    <span className="chip">
      <label style={{ display: 'inline-flex', alignItems: 'center', gap: 'inherit' }}>
        <span className="muted">{label}</span>
        <select aria-label={label} aria-describedby={id} className={mono ? 'mono' : undefined} style={BARE} value={value} disabled={disabled} onChange={(e) => onChange(e.target.value)}>
          {options.map((o) => <option key={o.value} value={o.value}>{o.text}</option>)}
        </select>
        <Down />
      </label>
      {mark && <GuessMark field={label.toLowerCase()} marked={mark.marked} onClear={mark.onClear} />}
    </span>
  )
}

/** What became of a start that didn't simply succeed, and what can be done next. */
/** A link to the session just started; a plain click hands over (keeping the draft as the page says). */
function OpenSession({ id, onOpen }: { id: string; onOpen: (id: string) => void }) {
  return <AppLink to={{ page: 'session', id }} className="btn btn-sm" onNavigate={() => onOpen(id)}>Open the session</AppLink>
}

export function Outcome({ state, onAnyway, onSendAgain, onSendAnyway, onOpen }: {
  state: StartState; onAnyway: () => void; onSendAgain: () => void; onSendAnyway?: () => void; onOpen: (id: string) => void
}) {
  if (state.phase === 'refused') return <p className="t-meta bad" role="status">{state.error.message} No session was started; your message is still here.</p>
  if (state.phase === 'unsure') {
    return (
      <div className="notice" role="status">
        <div className="col-4 grow">
          <span className="t-label">Seal didn't confirm that the session was started.</span>
          <span>It may already be in the session list. Look there before starting it again.</span>
        </div>
        <button type="button" className="btn btn-sm" onClick={onAnyway}>Start anyway</button>
      </div>
    )
  }
  if (state.phase === 'not-prepared') {
    return (
      <div className="notice" role="status">
        <div className="col-4 grow">
          <span className="t-label">The session was started, but setting it up failed, so the first message wasn't sent.</span>
          <span>{state.error.message} Your message is still here.</span>
        </div>
        {onSendAnyway && <button type="button" className="btn btn-sm" onClick={onSendAnyway}>Send anyway</button>}
        <OpenSession id={state.sessionId} onOpen={onOpen} />
      </div>
    )
  }
  if (state.phase === 'not-sent') {
    return (
      <div className="notice" role="status">
        <div className="col-4 grow">
          <span className="t-label">The session was started, but Seal didn't take the first message.</span>
          <span>{state.error.message} Your message is still here.</span>
        </div>
        <button type="button" className="btn btn-sm" onClick={onSendAgain}>Send again</button>
        <OpenSession id={state.sessionId} onOpen={onOpen} />
      </div>
    )
  }
  if (state.phase === 'send-unsure') {
    return (
      <div className="notice" role="status">
        <div className="col-4 grow">
          <span className="t-label">The session was started, but Seal didn't confirm the first message arrived.</span>
          <span>Open the session and check its messages before sending it again.</span>
        </div>
        <OpenSession id={state.sessionId} onOpen={onOpen} />
      </div>
    )
  }
  return null
}

/**
 * The one-off agent definition: a file dropped here or chosen, or text
 * pasted in. Its text is the session's whole agent prompt.
 */
export function AgentFileDrop({ file, onFile, disabled }: { file: Pick<AgentFile, 'name'> | null; onFile: (f: AgentFile | null) => void; disabled: boolean }) {
  const input = useRef<HTMLInputElement>(null)
  const [over, setOver] = useState(false)
  const [pasting, setPasting] = useState(false)
  const [pasted, setPasted] = useState('')
  const [problem, setProblem] = useState<string | null>(null)
  const use = (name: string, content: string) => {
    const r = agentFileFrom(name, content)
    setProblem(r.ok ? null : r.problem)
    if (r.ok) { onFile(r.file); setPasting(false); setPasted('') }
  }
  const read = async (f: File | undefined) => { if (f) use(f.name, await f.text()) }
  const drop = (e: DragEvent) => {
    e.preventDefault()
    e.stopPropagation()
    setOver(false)
    if (!disabled) void read(e.dataTransfer.files[0])
  }
  return (
    <div className="field">
      <span className="field-label">Use a one-off agent file</span>
      <div
        className={over ? 'file-drop is-over' : 'file-drop'}
        onDragOver={(e) => { e.preventDefault(); e.stopPropagation(); setOver(true) }}
        onDragLeave={() => setOver(false)}
        onDrop={drop}
      >
        <input ref={input} type="file" accept=".md,.txt,.toml" hidden aria-label="Agent file" onChange={(e) => { void read(e.target.files?.[0]); e.target.value = '' }} />
        {file ? (
          <>
            <span className="mono">{file.name}</span>
            <button type="button" className="btn btn-sm" disabled={disabled} onClick={() => onFile(null)}>Remove</button>
          </>
        ) : pasting ? (
          <div className="col-8 grow">
            <textarea
              className="input mono"
              rows={6}
              aria-label="Agent definition"
              placeholder="Paste the agent definition: its prompt, with or without front matter."
              value={pasted}
              disabled={disabled}
              onChange={(e) => { setPasted(e.target.value); setProblem(null) }}
            />
            <div className="row-8">
              <button type="button" className="btn btn-sm" disabled={disabled || pasted.trim() === ''} onClick={() => use(PASTED_AGENT, pasted)}>Use this definition</button>
              <button type="button" className="btn btn-sm" disabled={disabled} onClick={() => { setPasting(false); setPasted(''); setProblem(null) }}>Cancel</button>
            </div>
          </div>
        ) : (
          <>
            <span className="muted">Drop a .md or .txt file here to use as the system prompt, or</span>
            <button type="button" className="btn btn-sm" disabled={disabled} onClick={() => input.current?.click()}>Choose a file</button>
            <button type="button" className="btn btn-sm" disabled={disabled} onClick={() => setPasting(true)}>Paste it</button>
          </>
        )}
      </div>
      {problem && <p className="field-error" role="status">{problem}</p>}
    </div>
  )
}

/** The provider and model an agent brings, if it names both. */
function agentModelOf(agents: readonly Agent[], id: string | null): ModelOption | null {
  const a = id === null ? undefined : agents.find((x) => x.id === id)
  return a?.provider && a.model ? { provider: a.provider, model: a.model } : null
}

/** Every session starts here: describe the task, pick agent and model, start. */
export function NewSessionPage({ drafts, first }: { drafts: Drafts; first: boolean }) {
  const ports = usePorts()
  const draft = useStore(drafts.draft(NEW_SESSION_DRAFT))
  // The form, its files and its proposals outlive this page: leaving for another
  // tab unmounts it, and coming back must find the form exactly as it was, and
  // must not ask the decision model the same question again.
  const [session] = useState(() => newSession(ports))
  const { form: formStore, suggestions, tray } = session
  const form = useStore(formStore)
  const { repo, agentId, noAgent, model, branch, frontMatter, agentFile, announce } = form
  const guessed = useMemo(() => new Set(form.guessed), [form.guessed])
  const [agentsRes] = useState(() => createResource(() => listAgents(ports)))
  const [modelsRes] = useState(() => createResource(() => listProviderModels(ports)))
  const agents = useStore(agentsRes).data ?? []
  const [providersRes] = useState(() => createResource(() => listProviders(ports)))
  const providersNow = useStore(providersRes)
  const modelsNow = useStore(modelsRes)
  const providers = providersNow.data ?? []
  const providerModels = modelsNow.data ?? []
  const usable = usableProviders(providerModels, providers)
  const models = modelOptions(providerModels, providers).filter((m) => usable.some((p) => p.name === m.provider))
  // Known only once both lists came back; until then nothing is said about providers.
  const noProvider = providersNow.phase === 'ready' && modelsNow.phase === 'ready' && usable.length === 0
  const defaultProvider = providers.find((p) => p.isDefault)?.name ?? null
  const [reposRes] = useState(() => createResource(() => listRepos(ports)))
  const [uiStateRes] = useState(() => createResource(() => getUiState(ports)))
  const remembered = useStore(uiStateRes).data
  const reposNow = useStore(reposRes)
  const repoFacts: RepoFacts = {
    registered: (reposNow.data ?? []).map((r) => ({ id: r.id, url: r.url })),
    history: remembered?.repoHistory ?? [],
    loading: reposNow.phase === 'loading',
    failed: reposNow.phase === 'failed',
  }
  const live = useLive()
  // Every list follows its changes: agents, providers and repositories added or removed elsewhere show up here.
  useEffect(() => followChanges(live, 'agent-defs', agentsRes.reload), [live, agentsRes])
  useEffect(() => followChanges(live, 'repos', reposRes.reload), [live, reposRes])
  useEffect(() => {
    const offA = followChanges(live, 'providers', providersRes.reload)
    const offB = followChanges(live, 'providers', modelsRes.reload)
    return () => { offA(); offB() }
  }, [live, providersRes, modelsRes])
  // The machine picker is shown only when there is more than one machine to choose; none chosen leaves it to Seal.
  const [machinesRes] = useState(() => createResource(() => listMachines(ports)))
  useEffect(() => followChanges(live, 'machines', machinesRes.reload), [live, machinesRes])
  const picker = machinePicker(useStore(machinesRes).data)
  const machineChoice = form.machine
  const machine = chosenMachine(picker, machineChoice)
  // Setting a field by hand marks it as the person's own, which no proposal may
  // then overwrite. `touched` lives in the form (see `newSession`) so that the
  // mark survives a visit to another tab.
  const setModel = formStore.setModel
  const setRepo = formStore.setRepo
  const setAgent = formStore.setAgent
  const setNoAgentChosen = formStore.setNoAgent
  const setMachine = formStore.setMachine
  const ready = remembered !== undefined && providersNow.phase === 'ready' && modelsNow.phase === 'ready'
  useEffect(() => {
    if (!ready || formStore.get().restored) return
    formStore.setRestored()
    const was = formStore.get().touched
    const last = remembered?.last ?? null
    // A value the person set, or a guess already filled, is not replaced by what the
    // last session used. The form keeps everything else across a visit, so this runs
    // once per `generation`: `reset()` makes the remembered choices come back.
    if (!was.model) formStore.put({ model: restoredModel(last, { providers: usable }) })
    if (!was.repo && last && last.repo.trim() !== '') formStore.put({ repo: last.repo })
  }, [ready, remembered, usable, formStore, form.generation])
  // A repository from Settings that signs in with a token offers its branches; they load when it is picked.
  const [branchLoader] = useState(() => createBranchLoader((id) => listBranches(ports, id)))
  // Shown again when the repositories from Settings change, so a listing that failed is tried again then.
  const registeredRepos = reposNow.data
  const branchSource = useMemo(() => branchesFrom(registeredRepos ?? [], repo), [registeredRepos, repo])
  useEffect(() => branchLoader.show(branchSource), [branchLoader, branchSource])
  const branchList = useStore(branchLoader)
  // The feature flag is a compile-time constant on the server today, so in a real
  // build it is always on; "off" is exercised by stubbing the features list.
  const suggestOn = useFeature('suggest')
  // The store outlives this render, so it reads the flag live: it is false on the
  // first render (the server's feature list has not arrived) and true a moment
  // later. Handing it over on every render keeps that true across visits.
  session.enableSuggest(suggestOn)
  const answer = useStore(suggestions)
  const hasRepo = repo.trim() !== ''
  const setupProblem = (hasRepo ? repoProblem(repo) : null) ?? (hasRepo ? branchProblem(branch) : null)
  const setupApi: SetupApi = {
    setupRepo: (id, url, b) => setupRepo(ports, id, url, b),
    setPrompt: (id, text, name) => setSessionPrompt(ports, id, text, name),
    setFrontMatter: (id, on) => setSealFrontMatter(ports, id, on),
    remember: (url) => addRepoHistory(ports, url),
    clearAgent: (id) => clearSessionAgent(ports, id),
  }
  // Files wait in the tray until the session exists; then they upload, and the first message names them.
  useTrayLimits()
  const files = useStore(tray)
  const [start] = useState(() => createStart({
    create: (choice) => createSession(ports, choice),
    send: async (id, text): Promise<Result<unknown>> => {
      if (!(await tray.uploadTo(id))) {
        return { ok: false, error: { kind: 'refused', message: TRAY_BLOCK_TEXT[tray.block(text, isCommand) ?? 'failed'] } }
      }
      const ids = tray.ids()
      const r = await sendMessage(ports, id, text, ids)
      if (r.ok) tray.sent(ids)
      return r.ok ? r : { ok: false, error: { ...r.error, message: sendRefusalText(r.error, attachmentLimits(ports).limits() ?? undefined) } }
    },
  }))
  const state = useStore(start)
  const busy = state.phase === 'creating' || state.phase === 'preparing' || state.phase === 'sending'
  const blank = draft.text.trim() === '' && files.chips.length === 0
  const filesBlock = tray.block(draft.text, isCommand)
  // Before Start the files only wait; a failed or unconfirmed one, or a command, stops the start.
  const filesStop = filesBlock === 'uploading' ? null : filesBlock
  const drop = useDropAndPaste(tray, !busy)

  const open = (id: string, keepText: boolean) => {
    if (keepText) drafts.set(id, draft.text)
    drafts.set(NEW_SESSION_DRAFT, '')
    // A session was made with this form, so the next visit starts fresh: nothing
    // carried over, nothing marked as guessed, and the remembered choices restored.
    formStore.reset()
    navigate({ page: 'session', id })
  }
  const shown = useRef(true)
  useEffect(() => { shown.current = true; return () => { shown.current = false } }, [])
  // Only a finished start leaves the page, and only while the page is still shown.
  const leaveIfStarted = (s: StartState) => { if (s.phase === 'started' && shown.current) open(s.sessionId, false) }
  // A repository brings its own agent unless one (or None) is chosen; an agent file only counts without a repository.
  const setup = setupFor({ repo: hasRepo ? { url: repo, branch } : null, agent: agentId, noAgent, agentFile, frontMatter })
  const chosenAgent = setup.agent
  // The repository's own agent runs only when no agent and not None is chosen.
  const repoAgent = hasRepo && chosenAgent === null && setup.noAgent !== true
  const facts: ModelFacts = {
    providers: usable,
    options: models,
    typedBefore: remembered?.typedModels ?? [],
    loading: providersNow.phase === 'loading' || modelsNow.phase === 'loading',
    defaultText: defaultModelText({
      repo: repoAgent,
      agentChosen: chosenAgent !== null,
      agentModel: agentModelOf(agents, chosenAgent),
      // The gateway falls back to the default agent's model whenever none is sent.
      defaultAgentModel: agentModelOf(agents, defaultAgentId(agents)),
      providers: usable,
    }),
  }
  /** Keep the choices for next time, once a session exists; only a help, so a failure changes nothing. */
  const rememberChoices = () => {
    void putLastOptions(ports, { provider: model?.provider ?? '', model: model?.model ?? '', typed: isTyped(model, facts), repo: hasRepo ? repo.trim() : '' })
    if (model && isTyped(model, facts)) void addTypedModel(ports, model.model)
  }
  const submit = async (anyway = false) => {
    if (blank || filesStop || setupProblem || noProvider) return
    const prepare = needsSetup(setup) ? (id: string) => prepareSession(setupApi, id, setup) : undefined
    const s = await start.start(draft.text, onMachine(startChoice(agents, chosenAgent, model), machine), { anyway, prepare })
    if ('sessionId' in s) rememberChoices()
    leaveIfStarted(s)
  }
  const def = defaultAgentId(agents)
  const provider = startChoice(agents, chosenAgent, model).provider ?? defaultProvider
  const settled = state.phase === 'idle' || state.phase === 'refused'
  // An agent file stands in for the agent only without a repository.
  const fileUsed = agentFile !== null && !hasRepo

  // The ask effect is declared AFTER the restoration effect above, so `restoredModel`
  // has already run when the first proposal can merge (design §8.2 guard 5).
  const formValues: FormValues = {
    repo,
    agentId,
    noAgent,
    model,
    machine: machineChoice,
  }
  const baseline: Baseline = {
    repo: remembered?.last?.repo ?? '',
    model: restoredModel(remembered?.last ?? null, { providers: usable }),
    // agent and machine have no remembered value, so clearing them empties them.
  }
  const shownControls = { machine: picker.shown, agentFile: fileUsed }
  const openNow = openFields(formValues, form.touched, suggestions.cleared(), shownControls)
  const ctx: EffectiveCtx = {
    agents,
    picker,
    hasRepo,
    noAgent,
    defaultProvider,
    defaultAgentId: def,
    modelFacts: facts,
  }
  // Ask when the message settles. A command is not a task description, and three
  // words leave a decision model too little to beat the remembered baseline.
  const worthy = worthAsking(draft.text)
  useEffect(() => {
    if (!suggestOn || !worthy) return
    suggestions.ask({ message: draft.text, open: openNow, known: hasRepo ? { repo: repo.trim() } : {} })
    // Only the message, the open set and the known repo change the request.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [suggestOn, worthy, draft.text, hasRepo, repo, openNow.join(',')])
  // Merge an answer once both the form and the ask are settled. Guard 3 (a focused
  // or open control) and guard 4 (past Start) are properties of this moment, so
  // they are decided here rather than in the store.
  useEffect(() => {
    if (!suggestOn || !worthy) return
    if (answer.suggestions === undefined || Object.keys(answer.suggestions).length === 0) return
    if (!settled) return
    const active = document.activeElement as Element | null
    const chip = active?.closest('.chip') ?? null
    const skip = new Set<Guessable>()
    for (const g of ['repo', 'agent', 'model', 'machine'] as const) {
      const label = chip?.querySelector(`[aria-label="${g === 'repo' ? 'Repository' : g === 'agent' ? 'Agent' : g === 'model' ? 'Model' : 'Machine'}"]`)
      if (label !== null && label !== undefined) skip.add(g)
    }
    if (chip?.querySelector('[aria-expanded="true"]') != null) {
      // A control with its list open must not have its rows replaced under the pointer.
      for (const g of ['repo', 'model'] as const) skip.add(g)
    }
    const merged = mergeGuesses(formValues, baseline, answer.suggestions, form.touched, suggestions.cleared(), ctx, skip)
    const changed: string[] = []
    const patch: FormPatch = {}
    if (merged.values.repo !== formValues.repo) { patch.repo = merged.values.repo; changed.push('Repository') }
    if (merged.values.agentId !== formValues.agentId || merged.values.noAgent !== formValues.noAgent) {
      patch.agentId = merged.values.agentId
      patch.noAgent = merged.values.noAgent
      changed.push('Agent')
    }
    if (merged.values.model !== formValues.model) { patch.model = merged.values.model; changed.push('Model') }
    if (merged.values.machine !== formValues.machine) { patch.machine = merged.values.machine; changed.push('Machine') }
    if (changed.length > 0) { formStore.put(patch); formStore.setAnnounce(`${changed.join(', ')} guessed.`) }
    // Carry a standing mark over when this answer changed nothing there, or the
    // summary row would blink off between two identical answers. `setGuessed`
    // publishes only a real change, so merging the same answer twice is a no-op.
    formStore.setGuessed([...new Set([...form.guessed, ...merged.guessed])])
  }, [suggestOn, worthy, answer, settled, formValues.repo, formValues.agentId, formValues.noAgent, formValues.model, formValues.machine, form.touched, form.guessed, baseline, ctx, formStore])
  // Start is never delayed by a proposal, and nothing changes after it.
  useEffect(() => {
    if (!settled) suggestions.reset()
  }, [settled, suggestions])
  const clearOne = (g: Guessable) => {
    suggestions.clear(g)
    formStore.setGuessed(form.guessed.filter((x) => x !== g))
    formStore.setAnnounce(`Cleared the guessed ${g}.`)
  }
  const clearAllGuesses = () => {
    suggestions.clearAll([...form.guessed])
    formStore.setGuessed([])
    formStore.setAnnounce('')
  }

  return (
    <main className="main" aria-label="New session">
      <div className="page-head"><span className="t-head clip">New session</span></div>
      <div className="col-16" style={{ padding: '48px 32px 0', maxWidth: 784, overflowY: 'auto' }}>
        {first && <p className="t-body muted">Setup is complete. Every session starts here, with a message.</p>}
        <h1 className="t-title">What should the agent do?</h1>
        <div className="composer is-large" style={{ margin: '8px 0 0' }} {...drop.zone}>
          <DropHint over={drop.over} />
          <textarea
            rows={5}
            aria-label="First message to the agent"
            placeholder="Describe the task. For example: add a test for the cron parser and make it pass."
            value={draft.text}
            readOnly={busy}
            onChange={(e) => { drafts.set(NEW_SESSION_DRAFT, e.target.value); start.reset() }}
            onKeyDown={(e) => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) { e.preventDefault(); void submit() } }}
            onPaste={drop.onPaste}
          />
          <AttachedFiles tray={tray} provider={provider} waitsForSession={state.phase === 'idle' || state.phase === 'refused' || state.phase === 'creating' || state.phase === 'unsure' || state.phase === 'preparing'} />
          <div className="composer-bar" style={{ flexWrap: 'wrap' }}>
            <RepoBox
              facts={repoFacts}
              value={repo}
              onChange={(u) => { setRepo(u); start.reset() }}
              disabled={busy}
              mark={suggestOn ? { marked: guessed.has('repo'), onClear: () => { clearOne('repo'); formStore.put({ repo: clearGuess('repo', formValues, baseline).repo }) } } : undefined}
            />
            <Picker
              label="Agent"
              value={fileUsed ? '' : noAgent ? NONE : agentId ?? ''}
              onChange={(v) => { if (v === NONE) setNoAgentChosen(true); else { setNoAgentChosen(false); setAgent(v === '' ? null : v) } }}
              disabled={fileUsed}
              mark={suggestOn ? { marked: guessed.has('agent'), onClear: () => { clearOne('agent'); const c = clearGuess('agent', formValues, baseline); formStore.put({ agentId: c.agentId, noAgent: c.noAgent }) } } : undefined}
              options={[
                { value: '', text: fileUsed ? 'The agent file' : hasRepo ? `The repository's, else ${def ?? 'none'}` : def ? `Default (${def})` : NO_AGENT },
                // With a default agent or a repository's own, "None" is the only way to start without one.
                ...(def || hasRepo || noAgent ? [{ value: NONE, text: 'None' }] : []),
                ...agents.map((a) => ({ value: a.id, text: `${a.displayName ?? a.id}${a.isDefault ? ' (default)' : ''}` })),
              ]}
            />
            <ModelBox
              facts={facts}
              value={model}
              onChange={setModel}
              disabled={busy}
              markModel={suggestOn ? { marked: guessed.has('model'), onClear: () => { clearOne('model'); formStore.put({ model: clearGuess('model', formValues, baseline).model }) } } : undefined}
            />
            {hasRepo && (
              <BranchBox list={branchList} value={branch} onChange={(b) => { formStore.setBranch(b); start.reset() }} disabled={busy} />
            )}
            {picker.shown && (
              <Picker
                label="Machine"
                mono
                value={machine ?? ''}
                disabled={busy}
                onChange={(v) => setMachine(v === '' ? null : v)}
                mark={suggestOn ? { marked: guessed.has('machine'), onClear: () => { clearOne('machine'); formStore.put({ machine: clearGuess('machine', formValues, baseline).machine }) } } : undefined}
                options={[{ value: '', text: picker.defaultName ? `Default (${picker.defaultName})` : 'Default' }, ...picker.names.map((n) => ({ value: n, text: n }))]}
              />
            )}
            <span className="push" />
            <AttachButton tray={tray} disabled={busy} />
          </div>
        </div>
        {hasRepo ? (
          <p className="hint">Runs the repository's .agents/agents.md when it has one, unless you choose an agent here.</p>
        ) : (
          <p className="hint">Agent and model come from setup unless you choose others here.</p>
        )}
        {suggestOn && (
          <GuessAnnouncer
            message={announce}
            standing={guessed.size > 0}
            onClearAll={clearAllGuesses}
          />
        )}
        {repoFacts.failed && <p className="t-meta warn" role="status">Seal couldn't list the repositories from Settings. You can still type an address.</p>}
        {setupProblem && <p className="field-error" role="status">{setupProblem}</p>}
        {noProvider && (
          <p className="t-meta warn" role="status">
            No provider can answer yet: set an API key or install Ollama.{' '}
            <AppLink to={{ page: 'settings', section: 'providers' }}>Open Settings › Providers</AppLink>
          </p>
        )}
        <label className="check">
          <input type="checkbox" checked={frontMatter} disabled={busy} onChange={(e) => formStore.setFrontMatter(e.target.checked)} />
          {repoAgent ? "Add Seal's guidance to the repository's agent" : 'Add Seal Harness front matter'}
        </label>
        <p className="hint" style={{ marginTop: -8 }}>
          {repoAgent
            ? (frontMatter
              ? "Seal adds its tool guidance and lists the skills and agents the agent can use, including the repository's own .agents/skills."
              : "The repository's .agents/agents.md is the whole prompt; its skills are not listed to the agent.")
            : (frontMatter ? "Seal's guidance and skills are added to the agent's prompt." : "The agent's prompt is used on its own, with nothing added.")}
        </p>
        {!hasRepo && <AgentFileDrop file={agentFile} onFile={formStore.setAgentFile} disabled={busy || !settled} />}
        {filesStop && <p className="t-meta warn" role="status">{TRAY_BLOCK_TEXT[filesStop]}</p>}
        <Outcome
          state={state}
          onAnyway={() => void submit(true)}
          onSendAgain={() => void start.sendAgain(draft.text).then(leaveIfStarted)}
          onSendAnyway={() => void start.sendAnyway(draft.text).then(leaveIfStarted)}
          onOpen={(id) => open(id, state.phase === 'not-sent' || state.phase === 'not-prepared')}
        />
        <div className="row-16">
          <button type="button" className="btn btn-primary" disabled={blank || busy || filesStop !== null || setupProblem !== null || noProvider || !settled} onClick={() => void submit()}>
            {busy && <span className="spin" aria-hidden="true" />}
            {state.phase === 'preparing' ? (hasRepo ? 'Setting up the repository…' : 'Setting up the session…') : busy ? 'Starting…' : 'Start session'}
          </button>
          <span className="hint">Ctrl Enter also starts it. Nothing is cloned until you start.</span>
        </div>
      </div>
    </main>
  )
}
