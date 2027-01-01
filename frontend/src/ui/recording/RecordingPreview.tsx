import { useEffect, useId, useMemo, useRef } from 'react'
import { note } from '../../core/recording/recorder'
import type { Recorder } from '../../core/recording/recorder'
import { useStore } from '../bind/core'
import { formatSize } from '../../core/files/format'

/**
 * What was recorded: played back before it goes anywhere, with its length and
 * size, and the choice to keep it or drop it.
 *
 * Focus lands on Save, the only outcome that keeps the take: Discard is
 * irreversible and must not be one stray Enter away. Escape discards, as the
 * requirements freeze. A capture with no bytes still opens here — it is the only
 * place that says nothing was captured.
 */
export function RecordingPreview({ recorder, onClose }: { recorder: Recorder; onClose: () => void }) {
  const state = useStore(recorder)
  const id = useId()
  const saveRef = useRef<HTMLButtonElement>(null)
  const discardRef = useRef<HTMLButtonElement>(null)
  const ready = state.s === 'ready' ? state : null
  const bytes = ready?.bytes ?? null

  // Derived from the bytes during render, and revoked when they change or the
  // dialog closes: one URL per recording, and none left behind.
  const url = useMemo(() => (bytes ? URL.createObjectURL(bytes) : null), [bytes])
  useEffect(() => () => { if (url) URL.revokeObjectURL(url) }, [url])

  // Save keeps the take and is the only non-destructive outcome; with nothing to
  // save, Discard is the only action there is. Keyed on the preview opening, not
  // on the bytes: a capture with no bytes must still take the focus.
  useEffect(() => {
    if (!ready) return
    ;(ready.bytes ? saveRef.current : discardRef.current)?.focus()
    // eslint-disable-next-line react-hooks/exhaustive-deps -- opens once per recording
  }, [ready])

  if (!ready) return null

  const discard = () => { recorder.discard(); onClose() }
  // Save keeps the take: the dialog stays open (the report dialog takes over in WU-5).
  const save = () => { recorder.save() }
  const facts = bytes ? `${Math.round(ready.ms / 1000)} seconds · ${formatSize(bytes.size)}` : 'Nothing was captured.'

  return (
    <div className="scrim" style={{ position: 'fixed', zIndex: 10 }}>
      <div className="dialog rec-preview" role="dialog" aria-modal="true" aria-labelledby={`${id}-title`}
        onKeyDown={(e) => { if (e.key === 'Escape') { e.preventDefault(); discard() } }}>
        <div className="dialog-body">
          <h2 className="t-head" id={`${id}-title`}>Recorded video</h2>
          {/* Captions: the recording has no audio track at all, which is what this says. */}
          {url ? (
            <video className="rec-play" src={url} controls aria-label="The recording">
              <track kind="captions" label="No audio" />
            </video>
          ) : null}
          <p className="t-meta">{facts}</p>
        </div>
        <div className="dialog-actions">
          <button ref={discardRef} type="button" className="btn btn-danger" onClick={discard}>Discard</button>
          {bytes ? <button ref={saveRef} type="button" className="btn btn-primary" onClick={save}>Save</button> : null}
        </div>
      </div>
    </div>
  )
}

/** The band under the top bar: what the recorder cannot do, or that a press recorded nothing. */
export function RecorderNote({ recorder, address }: { recorder: Recorder; address: string }) {
  const state = useStore(recorder)
  const n = note(state, address)
  if (!n) return null
  return (
    <div className={n.tone === 'warn' ? 'rec-note is-warn' : 'rec-note t-meta muted'} role="status">{n.text}</div>
  )
}
