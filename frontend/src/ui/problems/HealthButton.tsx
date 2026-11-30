import type { ReactNode } from 'react'
import { healthLook, type HealthLook } from '../../core/health/summary'
import { useStore } from '../bind/core'
import { IdleDot, WarnTriangle } from '../kit/icons'
import { ConnectionStatus, useConnection } from '../shell/Connection'
import { navigate } from '../shell/router'
import { useProblemsStores } from './context'
import { Check } from './icons'

export function LookIcon({ look }: { look: HealthLook }) {
  if (look.tone === 'ok') return <span className="ok" style={{ display: 'flex' }}><Check /></span>
  if (look.tone === 'neutral') return <span style={{ display: 'flex' }}><IdleDot /></span>
  return <WarnTriangle />
}

const TONE: Record<HealthLook['tone'], string> = { ok: 'health', neutral: 'health', warn: 'health is-warn', bad: 'health is-bad' }

/**
 * The top bar's status. While live updates are down, or before the server's
 * health summary is known, it shows the connection state as before; once
 * both are known it shows the server's health and opens the health page.
 */
export function HealthButton(): ReactNode {
  const conn = useConnection()
  const summary = useStore(useProblemsStores().health)
  if (conn.s !== 'live' || summary === null) return <ConnectionStatus />
  const look = healthLook(summary)
  return (
    <button type="button" className={TONE[look.tone]} aria-label={`System health: ${look.text}`} title={look.text} onClick={() => navigate({ page: 'problems', section: 'health' })}>
      <LookIcon look={look} /><span className="clip">{look.text}</span>
    </button>
  )
}
