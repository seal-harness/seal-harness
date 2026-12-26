import { appearanceFor, CHOICES } from '../../core/appearance/theme'
import { usePorts, useStore } from '../bind/core'

/** Light, dark or the system's theme, for this browser. A choice applies at once, in every tab. */
export function AppearancePage() {
  const appearance = appearanceFor(usePorts().sharedStore)
  const { choice, kept } = useStore(appearance)
  return (
    <div className="editor">
      <div className="page-head">
        <h2 className="t-head">Appearance</h2>
      </div>
      <div className="editor-body">
        <div className="editor-form">
          <span className="t-meta">How Seal Harness looks in this browser. A choice applies at once, in every open tab, and is kept for next time.</span>
          <div className="field" role="radiogroup" aria-labelledby="theme-label">
            <span className="field-label" id="theme-label">Theme</span>
            {CHOICES.map((c) => (
              <label key={c.choice} className={`option${c.choice === choice ? ' is-selected' : ''}`}>
                <input type="radio" name="theme" checked={c.choice === choice} onChange={() => appearance.choose(c.choice)} />
                <span className="strong nowrap">{c.label}</span>
                <span className="muted clip">{c.about}</span>
              </label>
            ))}
            {kept ? null : <span className="hint">This browser would not keep the choice, so it applies to this tab until it is closed.</span>}
          </div>
        </div>
      </div>
    </div>
  )
}
