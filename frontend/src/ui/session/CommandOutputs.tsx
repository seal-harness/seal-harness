import type { CommandOutput } from '../../core/sessions/commands'

/** What commands sent from this page answered. Shown only here, never saved in the transcript. */
export function CommandOutputs({ outputs, onDismiss }: { outputs: readonly CommandOutput[]; onDismiss: (key: string) => void }) {
  if (outputs.length === 0) return null
  return (
    <>
      {outputs.map((o) => (
        <section key={o.key} className="card" aria-label={`Output of ${o.command}`} style={{ maxWidth: 720 }}>
          <div className="card-row">
            <span className="t-label">Command output</span>
            <span className="code clip">{o.command}</span>
            <span className="t-meta push nowrap">Not saved</span>
            <button type="button" className="btn btn-sm" onClick={() => onDismiss(o.key)}>Dismiss</button>
          </div>
          <div className="card-pad" style={{ paddingTop: 0 }}>
            <pre className="ask-input mono">{o.text}</pre>
          </div>
        </section>
      ))}
    </>
  )
}
