import { useState } from 'react'
import { createAction } from '../../core/actions/runner'
import { createContextPage, thresholdProblem } from '../../core/settings/context'
import { usePorts, useStore } from '../bind/core'
import { ChangedElsewhere, ChooseVersion } from './ChangedElsewhere'
import { SaveFailed, SaveStatus } from './results'
import { EditorLoadFailed, EditorLoading } from './states'
import { useFollowChanges } from './useFollowChanges'
import { useLeaveGuard } from './useLeaveGuard'

/**
 * When to warn that a session's context is nearly full. One form, no list.
 *
 * The purpose line and the trailing note are not decoration: the note is the
 * only place in the product where a person learns what the number means AND
 * that the warning fires once per session. Without it the setting is an
 * unexplained integer whose once-only behaviour is discoverable only by being
 * surprised by its absence.
 */
export function ContextPage() {
  const ports = usePorts()
  const [page] = useState(() => createContextPage(ports))
  useFollowChanges('context', page.state)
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
      ? <EditorLoadFailed what="the context threshold" error={state.error} onRetry={page.state.reload} />
      : <EditorLoading text="Loading the context threshold…" />
  }
  const drift = page.drift()
  const problem = draft ? thresholdProblem(draft, stored.bounds) : null
  const quiet = saving.phase === 'idle' || (saving.phase === 'done' && draft !== undefined)
  const { min, max } = stored.bounds.warnAtPercent
  const d = stored.defaults.warnAtPercent
  const value = form.warnAtPercent
  return (
    <div className="editor">
      <div className="page-head">
        <h2 className="t-head">Context</h2>
        {draft ? <span className="unsaved">Unsaved</span> : null}
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <span className="t-meta">Warn when a session's context is nearly full.</span>
          <div className="field">
            <label htmlFor="ctx-warn">Warn at (% of the context window)</label>
            <div className="row">
              <input id="ctx-warn" className="input mono" type="text" inputMode="numeric" style={{ width: 120 }}
                aria-describedby="ctx-warn-hint"
                value={value ?? String(d)} onChange={(e) => page.edit({ ...form, warnAtPercent: e.target.value })} />
              <button type="button" className="btn btn-sm" disabled={value === null || value === String(d)}
                onClick={() => page.edit({ ...form, warnAtPercent: null })}>Reset to default</button>
              {value === null ? <span className="t-meta">Default</span> : null}
            </div>
            <span className="hint" id="ctx-warn-hint">From {min} to {max} percent. Default {d} percent.</span>
          </div>
          <span className="hint">Warning: the session is at or above this share of the model's context window, once per session.</span>
        </div>
      </div>
      {drift === 'changed' ? <ChangedElsewhere what="setting" onKeepMine={page.keepMine} onTakeTheirs={page.revert} /> : null}
      {draft ? <SaveFailed state={saving} at={at} /> : null}
      <div className="editor-actions">
        <div className="editor-status" role="status">
          {drift === 'changed' ? <ChooseVersion />
            : problem ? <span className="hint">{problem}</span>
            : !quiet && saving.phase !== 'refused' && saving.phase !== 'failed' ? <SaveStatus state={saving} at={at} what="the threshold" />
            : draft ? <span className="unsaved">{drafts.kept ? 'Edited, not saved yet. Kept in this browser tab if you leave the page.' : 'Edited, not saved yet. This browser would not keep it, so it is lost if you leave the page.'}</span>
            : null}
        </div>
        <button type="button" className="btn btn-primary" disabled={!draft || problem !== null || drift === 'changed' || saving.phase === 'pending'} onClick={() => void save.start(undefined)}>Save changes</button>
        {draft ? <button type="button" className="btn" onClick={page.revert}>Revert</button> : null}
      </div>
    </div>
  )
}
