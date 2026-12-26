import { useEffect, useState } from 'react'
import { details, isPerfToggle, perf, perfGroups, perfReport, summary, togglePerf, PERF_KEY, type Perf, type PerfSnapshot } from '../../core/perf/perf'
import { usePorts } from '../bind/core'
import { copyText } from '../platform/clipboard'

/** The recorder's snapshot, redrawn at most once per frame however many samples arrive. */
function useSnapshot(p: Perf): PerfSnapshot {
  const ports = usePorts()
  const [snap, setSnap] = useState(() => p.get())
  useEffect(() => {
    let cancel: (() => void) | null = null
    const redraw = () => {
      cancel ??= ports.frames.request(() => {
        cancel = null
        setSnap(p.get())
      })
    }
    const off = p.subscribe(redraw)
    // Anything recorded before this subscribed.
    redraw()
    return () => {
      off()
      cancel?.()
    }
  }, [p, ports])
  return snap
}

/**
 * The performance panel: how long the transcript, the stream, requests to
 * Seal and drawing took, newest samples per operation. Ctrl Shift P (Cmd
 * Shift P on a Mac) shows or hides it, and the choice is kept in this
 * browser. Hidden, it draws nothing.
 */
export function PerfPanel({ recorder = perf }: { recorder?: Perf }) {
  const ports = usePorts()
  const snap = useSnapshot(recorder)
  const [copied, setCopied] = useState<'no' | 'yes' | 'failed'>('no')

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (!isPerfToggle(e)) return
      e.preventDefault()
      togglePerf(recorder, ports.sharedStore)
    }
    window.addEventListener('keydown', onKey)
    // Another tab of this browser turned it on or off.
    const off = ports.sharedStore.onChange((key) => {
      if (key === PERF_KEY || key === null) recorder.setEnabled(ports.sharedStore.get(PERF_KEY) === '1')
    })
    return () => {
      window.removeEventListener('keydown', onKey)
      off()
    }
  }, [recorder, ports])

  if (!snap.enabled) return null
  const groups = perfGroups(snap.operations)
  const copy = async () => setCopied((await copyText(perfReport(snap))) ? 'yes' : 'failed')

  return (
    <aside className="perf-panel" aria-label="Performance">
      <div className="perf-head">
        <span className="perf-title">Performance</span>
        <span className="push" />
        <button type="button" className="btn btn-xs" onClick={() => void copy()}>{copied === 'yes' ? 'Copied' : copied === 'failed' ? 'Copy failed' : 'Copy report'}</button>
        <button type="button" className="btn btn-xs" onClick={() => recorder.clear()}>Clear</button>
        <button type="button" className="btn btn-xs" aria-label="Hide the performance panel" title="Hide (Ctrl+Shift+P)" onClick={() => togglePerf(recorder, ports.sharedStore)}>Hide</button>
      </div>
      {groups.length === 0 ? <p className="perf-empty">No samples yet. Open a session to record some.</p> : null}
      {groups.map((g) => (
        <section key={g.label} className="perf-group" aria-label={g.label}>
          <h2 className="perf-group-label">{g.label}</h2>
          <ul>
            {g.operations.map((op) => {
              const s = summary(op.samples)
              const more = op.samples[0] ? details(op.samples[0]) : ''
              return (
                <li key={op.name} className="perf-op">
                  <span className="perf-name">{op.name}</span>
                  <span className="perf-nums">{s.last} ms · med {s.median} · max {s.max} · {s.samples}×{more ? ` · ${more}` : ''}</span>
                </li>
              )
            })}
          </ul>
        </section>
      ))}
    </aside>
  )
}
