import { useEffect } from 'react'
import { getTabs } from '../../core/api/tabs'
import { tabDestination } from '../../core/harness/tabs'
import { usePorts } from '../bind/core'
import { redirect } from '../shell/router'

/** Today's app's `/tab/<n>` address: asks Seal which tab that is now and opens its session or harness. */
export function TabAddress({ index }: { index: number }) {
  const ports = usePorts()
  useEffect(() => {
    let gone = false
    void getTabs(ports).then((r) => { if (!gone) redirect(r.ok ? tabDestination(r.value, index) : { page: 'start' }) })
    return () => { gone = true }
  }, [ports, index])
  return (
    <main className="main" aria-label="Opening tab">
      <div className="editor-body"><span className="result is-working" role="status"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Opening…</span></div>
    </main>
  )
}
