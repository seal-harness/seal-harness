import type { ReactNode } from 'react'
import { healthLook, type HealthLook } from '../../core/health/summary'
import { useStore } from '../bind/core'
import { AppLink } from '../kit/AppLink'
import { IdleDot, WarnTriangle } from '../kit/icons'
import { ConnectionStatus, useConnection } from '../shell/Connection'
import { useHealthStore } from './context'
import { Check } from './icons'

export function LookIcon({ look }: { look: HealthLook }) {
  if (look.tone === 'ok') return <span className="ok" style={{ display: 'flex' }}><Check /></span>
  if (look.tone === 'neutral') return <span style={{ display: 'flex' }}><IdleDot /></span>
  return <WarnTriangle />
}

const TONE: Record<HealthLook['tone'], string> = { ok: 'health is-icon', neutral: 'health is-icon', warn: 'health is-warn is-icon', bad: 'health is-bad is-icon' }

/**
 * The top bar's status. Once the server's summary is known it is one icon
 * whose words are its label and tooltip, so nothing in the bar is as wide as
 * a sentence; its link opens the status page. While live updates are down, or
 * before the summary is known, the connection state is shown in words: a lost
 * connection must not read as a mere triangle.
 */
export function HealthButton(): ReactNode {
  const conn = useConnection()
  const summary = useStore(useHealthStore())
  if (conn.s !== 'live' || summary === null) return <ConnectionStatus />
  const look = healthLook(summary)
  return (
    <AppLink to={{ page: 'status' }} className={TONE[look.tone]} aria-label={`Status: ${look.text}`} title={look.text}>
      <LookIcon look={look} />
    </AppLink>
  )
}
