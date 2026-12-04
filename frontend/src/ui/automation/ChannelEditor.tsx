import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import type { Channel } from '../../core/api/channels'
import { anyoneAllowed, channelProblems, channelTitle, fieldsOf, type ChannelFields, type ChannelsPage } from '../../core/automation/channels'
import { usePorts, useStore } from '../bind/core'
import { ConfirmDialog } from '../settings/ConfirmDialog'
import { Plus } from '../settings/icons'
import { SaveFailed, SaveStatus } from '../settings/results'
import { BackToList } from '../settings/steps'
import { ActionFailed } from './ActionFailed'
import { AddPersonDialog } from './AddPersonDialog'
import { ChannelPill } from './ChannelPill'
import { FieldError } from './FieldError'
import { RestartNotice } from './RestartNotice'
import { WhoMayWrite } from './WhoMayWrite'

/**
 * One channel. The stored token is never shown; a new one is typed into a
 * write-only field, sent once with Save, and cleared after Seal confirms it.
 */
export function ChannelEditor({ channel, page, onTyped, justMade }: { channel: Channel; page: ChannelsPage; onTyped: (typed: boolean) => void; justMade?: boolean }) {
  const ports = usePorts()
  const drafts = useStore(page.drafts)
  const draft = drafts.items[channel.id]
  const f = draft ?? fieldsOf(channel)
  const telegram = channel.kind === 'telegram'
  const problems = channelProblems(f, channel, channel.kind)
  const blocked = Object.keys(problems).length > 0
  const [token, setToken] = useState('')
  const [tokenSent, setTokenSent] = useState(false)
  const typeToken = (v: string) => { setToken(v); onTyped(v !== '') }
  const [at, setAt] = useState(0)
  const [save] = useState(() => createAction(async (t: string) => {
    setTokenSent(t !== '')
    const r = await page.save(channel.id, t)
    setAt(ports.clock.now())
    if (r.ok) typeToken('')
    return r
  }))
  const saving = useStore(save)
  const [asking, setAsking] = useState(false)
  const [remove] = useState(() => createAction(async () => {
    const r = await page.remove(channel.id)
    setAt(ports.clock.now())
    setAsking(false)
    if (r.ok) onTyped(false)
    return r
  }))
  const removing = useStore(remove)
  const edit = (patch: Partial<ChannelFields>) => page.edit(channel, { ...f, ...patch })
  const [adding, setAdding] = useState(false)
  const changed = draft !== undefined || token !== ''
  const quiet = saving.phase === 'idle' || (saving.phase === 'done' && changed)
  return (
    <div className="editor">
      <div className="page-head">
        <BackToList />
        <h2 className="t-head">{channelTitle(channel)}</h2>
        <ChannelPill channel={channel} />
        {changed ? <span className="unsaved">Unsaved</span> : null}
        <span className="t-meta">People on the list can start and drive sessions from {telegram ? 'Telegram' : 'Signal'}</span>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <div className="row-16">
            <div className="field grow">
              <label htmlFor="chLabel">Label</label>
              <input id="chLabel" className={problems.label ? 'input is-bad' : 'input'} type="text" autoComplete="off" value={f.label} onChange={(e) => edit({ label: e.target.value })}
                aria-invalid={problems.label ? true : undefined} aria-describedby={problems.label ? 'labelError' : undefined} />
              {problems.label ? <FieldError id="labelError" text={problems.label} /> : null}
            </div>
            <div className="field" style={{ width: 200 }}>
              <label htmlFor="chLimit">Message length limit</label>
              <input id="chLimit" className={problems.limit ? 'input is-bad' : 'input'} type="text" inputMode="numeric" autoComplete="off" placeholder="Seal's default" value={f.limit} onChange={(e) => edit({ limit: e.target.value })}
                aria-invalid={problems.limit ? true : undefined} aria-describedby={problems.limit ? 'limitError' : undefined} />
              {problems.limit ? <FieldError id="limitError" text={problems.limit} /> : null}
            </div>
          </div>
          {telegram ? (
            <div className="field">
              <label htmlFor="chToken">Bot token</label>
              <input id="chToken" className="input" type="password" autoComplete="new-password" spellCheck={false} placeholder={channel.authStatus === 'configured' ? 'A token is set' : 'No token is stored'} value={token} onChange={(e) => typeToken(e.target.value)} aria-describedby="chTokenHint" />
              <span className="hint" id="chTokenHint">Stored in the vault and never shown. Leave empty to keep the current token.</span>
            </div>
          ) : (
            <div className="field">
              <label htmlFor="chAccount">Signal account</label>
              <input id="chAccount" className={problems.account ? 'input mono is-bad' : 'input mono'} type="text" autoComplete="off" value={f.account} onChange={(e) => edit({ account: e.target.value })}
                aria-invalid={problems.account ? true : undefined} aria-describedby={problems.account ? 'accountError' : 'chAccountHint'} />
              {problems.account ? <FieldError id="accountError" text={problems.account} /> : <span className="hint" id="chAccountHint">The number Seal uses on Signal, or its Signal UUID.</span>}
            </div>
          )}
          <WhoMayWrite f={f} anyone={anyoneAllowed(channel)} problem={problems.who} onChange={edit}
            addButton={<button type="button" className="btn btn-sm" onClick={() => setAdding(true)}><Plus />Add person</button>} />
        </div>
      </div>
      {(saving.phase === 'done' || (justMade && saving.phase === 'idle')) && !changed ? <RestartNotice /> : null}
      {changed ? <SaveFailed state={saving} at={at} /> : null}
      <ActionFailed state={removing} at={at} title="The channel was not removed" />
      {changed && saving.phase === 'failed' && tokenSent ? <p className="editor-result warn">The token was sent before this failed, so Seal may already have stored it.</p> : null}
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {removing.phase === 'unknown' ? <span className="warn">No answer from Seal. The channel is still listed, so it was probably not removed.</span>
            : !quiet && saving.phase !== 'refused' && saving.phase !== 'failed' ? <SaveStatus state={saving} at={at} what="the channel" />
            : changed && blocked ? <span className="unsaved" id="chSaveWhy">Not saved. Fix the field marked above first.</span>
            : draft ? <span className="unsaved">{drafts.kept ? 'Edited, not saved yet. Kept in this browser tab, except a typed token.' : 'Edited, not saved yet. This browser would not keep it, so it is lost if you leave the page.'}</span>
            : token ? <span className="unsaved">The new token is sent when you save. It is lost if you leave.</span>
            : null}
        </div>
        <button type="button" className="btn btn-primary" disabled={!changed || blocked || saving.phase === 'pending'} aria-describedby={changed && blocked ? 'chSaveWhy' : undefined} onClick={() => void save.start(token)}>Save changes</button>
        {draft ? <button type="button" className="btn" onClick={() => page.revert(channel.id)}>Revert</button> : null}
        <button type="button" className="btn btn-danger push" onClick={() => setAsking(true)}>Remove channel</button>
      </div>
      {asking ? (
        <ConfirmDialog
          title={<>Remove {channelTitle(channel)}?</>}
          confirm="Remove channel"
          busy={removing.phase === 'pending'}
          onConfirm={() => void remove.start(undefined)}
          onCancel={() => setAsking(false)}
        >
          <p className="muted">This removes the channel{telegram ? ' and its stored token' : ''} from Seal's settings. This cannot be undone.</p>
          <p className="muted">If the channel is running, it keeps running until Seal restarts.</p>
          {changed ? <p className="muted">Your unsaved edits to this channel are dropped too.</p> : null}
        </ConfirmDialog>
      ) : null}
      {adding ? (
        <AddPersonDialog kind={channel.kind} title={channelTitle(channel)} people={f.people}
          onAdd={(p) => { edit({ people: [...f.people, p] }); setAdding(false) }} onCancel={() => setAdding(false)} />
      ) : null}
    </div>
  )
}
