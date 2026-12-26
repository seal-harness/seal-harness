const WARN_BIG = (
  <svg width="16" height="16" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>
)

/**
 * The item being edited was changed elsewhere after the edit started.
 * Nothing is overwritten until a version is chosen.
 */
export function ChangedElsewhere({ what, onKeepMine, onTakeTheirs }: { what: string; onKeepMine: () => void; onTakeTheirs: () => void }) {
  return (
    <div className="editor-result">
      <div className="notice" role="alert" style={{ maxWidth: 640 }}>
        <span className="warn" style={{ display: 'flex', padding: '4px 0' }} role="img" aria-label="Needs a decision">{WARN_BIG}</span>
        <div className="col-12 grow">
          <div className="col-4">
            <span className="t-head">This {what} was changed elsewhere while you were editing</span>
            <p>Nothing was overwritten. Your edits are in the form above, and the newer version is safe on the server. Choose which one to go on with.</p>
          </div>
          <div className="row-12" style={{ alignItems: 'flex-start' }}>
            <div className="col-4 grow"><button type="button" className="btn" onClick={onKeepMine}>Keep my version</button><span className="t-meta">Saving then replaces the newer change.</span></div>
            <div className="col-4 grow"><button type="button" className="btn" onClick={onTakeTheirs}>Load the newer version</button><span className="t-meta">Your edits here are dropped.</span></div>
          </div>
        </div>
      </div>
    </div>
  )
}

/** The action bar's line while the person still has to choose a version. */
export const ChooseVersion = () => (
  <span className="row-12"><span className="strong">Choose a version before saving.</span><span className="unsaved">Edited, not saved yet.</span></span>
)
