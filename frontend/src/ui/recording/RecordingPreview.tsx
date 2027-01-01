import type { Recorder } from '../../core/recording/recorder'
import type { ActionRecord } from '../../core/bugreport/action'
import type { Screenshot } from '../../core/capture/screenshot'
import { note } from '../../core/capture/note'
import { useStore } from '../bind/core'

/** The band under the top bar: what the recorder cannot do, or that a press recorded nothing. */
export function RecorderNote({ recorder, screenshot, action, address }: {
  recorder: Recorder
  screenshot: Screenshot
  action: ActionRecord
  address: string
}) {
  const rec = useStore(recorder)
  const shot = useStore(screenshot)
  const last = useStore(action).last
  const active = last === 'screenshot' ? shot : rec
  const n = note(last, active, address)
  if (!n) return null
  return (
    <div className={n.tone === 'warn' ? 'rec-note is-warn' : 'rec-note t-meta muted'} role="status">{n.text}</div>
  )
}
