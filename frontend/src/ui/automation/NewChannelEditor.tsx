import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { newChannelProblems, type ChannelsPage, type NewChannelFields } from '../../core/automation/channels'
import { checkSignalId } from '../../core/automation/people'
import { usePorts, useStore } from '../bind/core'
import { Plus } from '../settings/icons'
import { SaveFailed, SaveStatus } from '../settings/results'
import { BackToList } from '../settings/steps'
import { AddPersonDialog } from './AddPersonDialog'
import { FieldError } from './FieldError'
import { WhoMayWrite } from './WhoMayWrite'

/** The New channel form. Kept in the tab, except the token, which stays only in this form. */
export function NewChannelEditor({ page, onTyped, onCreated }: { page: ChannelsPage; onTyped: (typed: boolean) => void; onCreated: (id: string) => void }) {
  const ports = usePorts()
  useStore(page.newDrafts)
  const f = page.newForm()
  const [token, setToken] = useState('')
  const typeToken = (v: string) => { setToken(v); onTyped(v !== '') }
  const [adding, setAdding] = useState(false)
  const edit = (patch: Partial<NewChannelFields>) => page.editNew({ ...f, ...patch })
  const telegram = f.kind === 'telegram'
  const problems = newChannelProblems(f, token)
  const accountShown = !telegram && f.account.trim() !== '' && !checkSignalId(f.account).ok ? problems.account : undefined
  const why = Object.keys(problems).length === 0 ? null
    : !f.label.trim() || (telegram ? !token.trim() : !f.account.trim()) ? `Add a label and ${telegram ? 'a bot token' : 'the Signal account number'}.`
    : 'Fix the field marked above first.'
  const [at, setAt] = useState(0)
  const [create] = useState(() => createAction(async (t: string) => {
    const r = await page.create(t)
    setAt(ports.clock.now())
    if (r.ok) { typeToken(''); onCreated(r.value.id) }
    return r
  }))
  const state = useStore(create)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">New channel</h2>
        <span className="t-meta">Nothing is added until you press Add channel</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="field" role="radiogroup" aria-labelledby="nKindL">
            <span className="field-label" id="nKindL">Channel</span>
            <div className="row-12">
              {(['telegram', 'signal'] as const).map((k) => (
                <label key={k} className={f.kind === k ? 'option grow is-selected' : 'option grow'}>
                  <input type="radio" name="nKind" checked={f.kind === k} onChange={() => edit({ kind: k, people: [] })} /><span className="strong">{k === 'telegram' ? 'Telegram' : 'Signal'}</span>
                </label>
              ))}
            </div>
          </div>
          <div className="field">
            <label htmlFor="nLabel">Label</label>
            <input id="nLabel" className="input" type="text" autoComplete="off" value={f.label} onChange={(e) => edit({ label: e.target.value })} aria-describedby="nLabelHint" />
            <span className="hint" id="nLabelHint">Only a label, so you can tell channels apart.</span>
          </div>
          <div className="field">
            <label htmlFor="nLimit">Message length limit</label>
            <input id="nLimit" className={problems.limit ? 'input is-bad' : 'input'} type="text" inputMode="numeric" autoComplete="off" placeholder="Seal's default" value={f.limit} onChange={(e) => edit({ limit: e.target.value })}
              aria-invalid={problems.limit ? true : undefined} aria-describedby={problems.limit ? 'nLimitError' : 'nLimitHint'} />
            {problems.limit ? <FieldError id="nLimitError" text={problems.limit} /> : <span className="hint" id="nLimitHint">Longer replies are split into messages of at most this many characters. Optional.</span>}
          </div>
          {telegram ? (
            <div className="field">
              <label htmlFor="nToken">Bot token</label>
              <input id="nToken" className="input" type="password" autoComplete="new-password" spellCheck={false} value={token} onChange={(e) => typeToken(e.target.value)} aria-describedby="nTokenHint" />
              <span className="hint" id="nTokenHint">Stored in the vault. It is never shown again and never kept as a draft.</span>
            </div>
          ) : (
            <div className="field">
              <label htmlFor="nAccount">Signal account</label>
              <input id="nAccount" className={accountShown ? 'input mono is-bad' : 'input mono'} type="text" autoComplete="off" value={f.account} onChange={(e) => edit({ account: e.target.value })}
                aria-invalid={accountShown ? true : undefined} aria-describedby={accountShown ? 'nAccountError' : 'nAccountHint'} />
              {accountShown ? <FieldError id="nAccountError" text={accountShown} /> : <span className="hint" id="nAccountHint">The number Seal uses on Signal, with the country code, such as +44 7700 900001, or its Signal UUID.</span>}
            </div>
          )}
          <WhoMayWrite f={{ ...f, limit: '' }} anyone onChange={edit}
            addButton={<button type="button" className="btn btn-sm" onClick={() => setAdding(true)}><Plus />Add person</button>} />
          <span className="hint">People on the list can start and drive sessions. Approvals only work in the web app.</span>
        </div>
      </div>
      <SaveFailed state={state} at={at} title="The channel was not created" />
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {state.phase === 'pending' || state.phase === 'unknown' ? <SaveStatus state={state} at={at} what="the channel" />
            : why ? <span className="hint" id="why">{why}</span>
            : <span className="hint">Kept in this browser tab until you create it or cancel, except the token.</span>}
        </div>
        <button type="button" className="btn btn-primary" disabled={why !== null || state.phase === 'pending'} aria-describedby={why ? 'why' : undefined} onClick={() => void create.start(token)}>Add channel</button>
        <button type="button" className="btn" onClick={() => { typeToken(''); page.cancelNew() }}>Cancel</button>
      </div>
      {adding ? (
        <AddPersonDialog kind={f.kind} title={`the new ${telegram ? 'Telegram' : 'Signal'} channel`} people={f.people}
          onAdd={(p) => { edit({ people: [...f.people, p] }); setAdding(false) }} onCancel={() => setAdding(false)} />
      ) : null}
    </div>
  )
}
