import { useState } from 'react'
import type { Subagent } from '../../core/api/subagents'
import { causeSentence } from '../../core/setup/causes'
import { detailFor } from '../../core/transcript/detail'
import { openTranscript } from '../../core/transcript/session'
import { usePorts } from '../bind/core'
import { useLive } from '../bind/live'
import { AppLink } from '../kit/AppLink'
import { Transcript } from './Transcript'

/**
 * One sub-agent's own page: read-only.
 *
 * It has no message box and no composer, because a sub-agent takes no messages
 * from a person — its `ccPrompt` refuses them by design, so a composer here
 * would be a lie. One line of copy says why, so the page does not read as
 * broken.
 *
 * Above the transcript: who it is, how it ended, how long it ran, and what it
 * ran on. Steps and tokens are read here, on load, rather than per row — that
 * is where the requirements put them.
 */

const WRAP = { display: 'flex', flexDirection: 'column', height: '100%', minHeight: 0 } as const
const HEAD = { padding: '12px 24px', borderBottom: '1px solid var(--line)', flexShrink: 0 } as const
const BODY = { flex: 1, minHeight: 0, display: 'flex', flexDirection: 'column' } as const

const STATE_WORD: Record<string, string> = {
  starting: 'Starting',
  running: 'Running',
  done: 'Done',
  failed: 'Failed',
  stopped: 'Stopped',
}

/** How long it ran, or has been running. */
function elapsed(a: Subagent, now: number): string {
  const from = Date.parse(a.startedAt)
  const to = a.endedAt ? Date.parse(a.endedAt) : now
  if (Number.isNaN(from) || Number.isNaN(to) || to < from) return ''
  const s = Math.round((to - from) / 1000)
  if (s < 60) return `${s}s`
  const m = Math.floor(s / 60)
  return m < 60 ? `${m}m ${s % 60}s` : `${Math.floor(m / 60)}h ${m % 60}m`
}

export function SubagentPage({ parentId, childId, agent }: {
  parentId: string
  childId: string
  /** The row the panel already has, when the page was reached from it. */
  agent?: Subagent
}) {
  const ports = usePorts()
  const live = useLive()
  const now = ports.clock.now()
  // The child's transcript is read exactly as any other session's; the gateway
  // resolves the child directory for this id.
  const [transcript] = useState(() => openTranscript(ports, childId, live))
  // The same view setting the session page uses: how much of a transcript to show.
  const [detail] = useState(() => detailFor(ports.sharedStore))

  const state = agent?.state ?? null
  const word = state === null ? null : STATE_WORD[state] ?? null
  const colour = state === 'failed' ? 'var(--bad)' : state === 'stopped' ? 'var(--warn)' : state === 'done' ? 'var(--ok)' : 'var(--acc)'

  return (
    <div style={WRAP}>
      <header style={HEAD}>
        <div className="row" style={{ gap: 8, alignItems: 'baseline' }}>
          <AppLink to={{ page: 'session', id: parentId }}>Back to the session</AppLink>
          <span className="t-meta">/</span>
          <span className="strong">{agent?.agent ?? 'Sub-agent'}</span>
          {word ? <span className="t-meta" style={{ color: colour }}>{word}</span> : null}
          <span className="t-meta push">
            {agent ? elapsed(agent, now) : ''}
            {agent?.provider || agent?.model ? ` · on ${[agent?.provider, agent?.model].filter(Boolean).join(' / ')}` : ''}
          </span>
        </div>
        {state === 'failed' && agent?.cause
          ? <p role="status" style={{ margin: '6px 0 0', color: 'var(--bad)' }}>{causeSentence(agent.cause)}.</p>
          : null}
        <p className="t-meta" style={{ margin: '6px 0 0' }}>
          A sub-agent takes no messages from a person, so this page is read-only.
        </p>
      </header>
      <div style={BODY}>
        <Transcript transcript={transcript} agent={agent?.agent ?? 'Sub-agent'} detail={detail} />
      </div>
    </div>
  )
}

