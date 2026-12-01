import { useEffect, useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { LIMIT_KEYS } from '../../core/api/attachments'
import { createAttachmentsPage, LIMIT_TEXT, limitsProblem } from '../../core/settings/attachments'
import { followReconnects } from '../../core/settings/live'
import { usePorts, useStore } from '../bind/core'
import { useLive } from '../bind/live'
import { ChangedElsewhere, ChooseVersion } from './ChangedElsewhere'
import { SaveFailed, SaveStatus } from './results'
import { EditorLoadFailed, EditorLoading } from './states'
import { useLeaveGuard } from './useLeaveGuard'

/** The limits for files attached to messages. One form, no list. */
export function AttachmentsPage() {
  const ports = usePorts()
  const live = useLive()
  const [page] = useState(() => createAttachmentsPage(ports))
  // The gateway sends no change frame for these limits yet: they load again after a reconnect.
  useEffect(() => followReconnects(live, page.state.refresh), [live, page])
  const state = useStore(page.state)
  const drafts = useStore(page.drafts)
  const draft = drafts.items.form
  useLeaveGuard(draft !== undefined)
  const [at, setAt] = useState(0)
  const [save] = useState(() => createAction(async () => {
    const r = await page.save()
    setAt(ports.clock.now())
    return r
  }))
  const saving = useStore(save)
  const stored = state.data?.[0]
  const form = page.form()
  if (!stored || !form) {
    return state.phase === 'failed'
      ? <EditorLoadFailed what="attachment limits" error={state.error} onRetry={page.state.reload} />
      : <EditorLoading text="Loading attachment limits…" />
  }
  const drift = page.drift()
  const problem = draft ? limitsProblem(draft, stored.bounds) : null
  const quiet = saving.phase === 'idle' || (saving.phase === 'done' && draft !== undefined)
  return (
    <div className="editor">
      <div className="page-head">
        <h2 className="t-head">Attachments</h2>
        {draft ? <span className="unsaved">Unsaved</span> : null}
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <span className="t-meta">Limits for files attached to messages. Changes apply to the next file, without a restart.</span>
          {LIMIT_KEYS.map((k) => {
            const t = LIMIT_TEXT[k]
            const { min, max } = stored.bounds[k]
            const d = stored.defaults[k]
            const value = form[k]
            const id = `att-${k}`
            return (
              <div className="field" key={k}>
                <label htmlFor={id}>{t.label} ({t.unit})</label>
                <div className="row">
                  <input id={id} className="input mono" type="text" inputMode="numeric" style={{ width: 120 }} aria-describedby={`${id}-hint`}
                    value={value ?? String(d)} onChange={(e) => page.edit({ ...form, [k]: e.target.value })} />
                  <button type="button" className="btn btn-sm" disabled={value === null || value === String(d)}
                    onClick={() => page.edit({ ...form, [k]: null })}>Reset to default</button>
                  {value === null ? <span className="t-meta">Default</span> : null}
                </div>
                <span className="hint" id={`${id}-hint`}>{t.about} From {min} to {max} {t.unit}. Default {d} {t.unit}.</span>
              </div>
            )
          })}
        </div>
      </div>
      {drift === 'changed' ? <ChangedElsewhere what="setting" onKeepMine={page.keepMine} onTakeTheirs={page.revert} /> : null}
      {draft ? <SaveFailed state={saving} at={at} /> : null}
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {drift === 'changed' ? <ChooseVersion />
            : problem ? <span className="hint">{problem}</span>
            : !quiet && saving.phase !== 'refused' && saving.phase !== 'failed' ? <SaveStatus state={saving} at={at} what="the limits" />
            : draft ? <span className="unsaved">{drafts.kept ? 'Edited, not saved yet. Kept in this browser tab if you leave the page.' : 'Edited, not saved yet. This browser would not keep it, so it is lost if you leave the page.'}</span>
            : null}
        </div>
        <button type="button" className="btn btn-primary" disabled={!draft || problem !== null || drift === 'changed' || saving.phase === 'pending'} onClick={() => void save.start(undefined)}>Save changes</button>
        {draft ? <button type="button" className="btn" onClick={page.revert}>Revert</button> : null}
      </div>
    </div>
  )
}
