import { useEffect, useRef, useState } from 'react'
import { listAgents } from '../../core/api/agents'
import { createSession, listProviderModels, sendMessage } from '../../core/api/sessions'
import type { Drafts } from '../../core/drafts/drafts'
import { createResource } from '../../core/resources/resource'
import { NO_AGENT } from '../../core/sessions/agentName'
import { defaultAgentId, modelOptions, startChoice, type ModelOption } from '../../core/sessions/choices'
import { createStart, type StartState } from '../../core/sessions/start'
import { usePorts, useStore } from '../bind/core'
import { navigate } from '../shell/router'

/** The draft of the first message lives beside the sessions' own drafts. */
export const NEW_SESSION_DRAFT = 'new-session'

const Down = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M3 6 L8 11 L13 6" /></svg>
)
const BARE = { border: 0, background: 'transparent', color: 'inherit', font: 'inherit', padding: 0, appearance: 'none' } as const

function Picker({ label, value, onChange, options, mono }: {
  label: string; value: string; onChange: (v: string) => void; options: { value: string; text: string }[]; mono?: boolean
}) {
  return (
    <label className="chip">
      <span className="muted">{label}</span>
      <select aria-label={label} className={mono ? 'mono' : undefined} style={BARE} value={value} onChange={(e) => onChange(e.target.value)}>
        {options.map((o) => <option key={o.value} value={o.value}>{o.text}</option>)}
      </select>
      <Down />
    </label>
  )
}

function Outcome({ state, onAnyway, onSendAgain, onOpen }: {
  state: StartState; onAnyway: () => void; onSendAgain: () => void; onOpen: (id: string) => void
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
  if (state.phase === 'not-sent') {
    return (
      <div className="notice" role="status">
        <div className="col-4 grow">
          <span className="t-label">The session was started, but Seal didn't take the first message.</span>
          <span>{state.error.message} Your message is still here.</span>
        </div>
        <button type="button" className="btn btn-sm" onClick={onSendAgain}>Send again</button>
        <button type="button" className="btn btn-sm" onClick={() => onOpen(state.sessionId)}>Open the session</button>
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
        <button type="button" className="btn btn-sm" onClick={() => onOpen(state.sessionId)}>Open the session</button>
      </div>
    )
  }
  return null
}

/** Every session starts here: describe the task, pick agent and model, start. */
export function NewSessionPage({ drafts, first }: { drafts: Drafts; first: boolean }) {
  const ports = usePorts()
  const draft = useStore(drafts.draft(NEW_SESSION_DRAFT))
  const [agentsRes] = useState(() => createResource(() => listAgents(ports)))
  const [modelsRes] = useState(() => createResource(() => listProviderModels(ports)))
  const agents = useStore(agentsRes).data ?? []
  const models = modelOptions(useStore(modelsRes).data ?? [])
  const [agentId, setAgentId] = useState<string | null>(null)
  const [model, setModel] = useState<ModelOption | null>(null)
  const [start] = useState(() => createStart({
    create: (choice) => createSession(ports, choice),
    send: (id, text) => sendMessage(ports, id, text),
  }))
  const state = useStore(start)
  const busy = state.phase === 'creating' || state.phase === 'sending'
  const blank = draft.text.trim() === ''

  const open = (id: string, keepText: boolean) => {
    if (keepText) drafts.set(id, draft.text)
    drafts.set(NEW_SESSION_DRAFT, '')
    navigate({ page: 'session', id })
  }
  const shown = useRef(true)
  useEffect(() => { shown.current = true; return () => { shown.current = false } }, [])
  // Only a finished start leaves the page, and only while the page is still shown.
  const leaveIfStarted = (s: StartState) => { if (s.phase === 'started' && shown.current) open(s.sessionId, false) }
  const submit = async (anyway = false) => {
    if (blank) return
    leaveIfStarted(await start.start(draft.text, startChoice(agents, agentId, model), { anyway }))
  }
  const def = defaultAgentId(agents)
  const modelKey = (m: ModelOption) => `${m.provider}/${m.model}`

  return (
    <main className="main" aria-label="New session">
      <div className="page-head"><span className="t-head clip">New session</span></div>
      <div className="col-16" style={{ padding: '48px 32px 0', maxWidth: 784, overflowY: 'auto' }}>
        {first && <p className="t-body muted">Setup is complete. Every session starts here, with a message.</p>}
        <h1 className="t-title">What should the agent do?</h1>
        <div className="composer is-large" style={{ margin: '8px 0 0' }}>
          <textarea
            rows={5}
            aria-label="First message to the agent"
            placeholder="Describe the task. For example: add a test for the cron parser and make it pass."
            value={draft.text}
            readOnly={busy}
            onChange={(e) => { drafts.set(NEW_SESSION_DRAFT, e.target.value); start.reset() }}
            onKeyDown={(e) => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) { e.preventDefault(); void submit() } }}
          />
          <div className="composer-bar">
            <Picker
              label="Agent"
              value={agentId ?? ''}
              onChange={(v) => setAgentId(v === '' ? null : v)}
              options={[{ value: '', text: def ? `Default (${def})` : NO_AGENT }, ...agents.map((a) => ({ value: a.id, text: a.displayName ?? a.id }))]}
            />
            <Picker
              label="Model"
              mono
              value={model ? modelKey(model) : ''}
              onChange={(v) => setModel(models.find((m) => modelKey(m) === v) ?? null)}
              options={[{ value: '', text: agentId ? "The agent's" : 'Default' }, ...models.map((m) => ({ value: modelKey(m), text: m.model }))]}
            />
          </div>
        </div>
        <p className="hint">Agent and model come from setup unless you choose others here.</p>
        <Outcome state={state} onAnyway={() => void submit(true)} onSendAgain={() => void start.sendAgain(draft.text).then(leaveIfStarted)} onOpen={(id) => open(id, state.phase === 'not-sent')} />
        <div className="row-16">
          <button type="button" className="btn btn-primary" disabled={blank || busy || (state.phase !== 'idle' && state.phase !== 'refused')} onClick={() => void submit()}>
            {busy && <span className="spin" aria-hidden="true" />}
            {busy ? 'Starting…' : 'Start session'}
          </button>
          <span className="hint">Ctrl Enter also starts it.</span>
        </div>
      </div>
    </main>
  )
}
