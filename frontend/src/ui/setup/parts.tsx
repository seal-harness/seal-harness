import { useEffect, useRef, useState, useSyncExternalStore, type ReactNode } from 'react'
import { ChevronDown, ChevronRight } from '../kit/icons'
import { Logo } from '../kit/Logo'
import { copyText } from '../platform/clipboard'
import { useSystemTheme } from '../shell/useSystemTheme'

const stroke = { fill: 'none', stroke: 'currentColor', strokeWidth: 2.4, strokeLinecap: 'round', strokeLinejoin: 'round' } as const

export const CheckIcon = ({ size = 12 }: { size?: number }) => (
  <svg width={size} height={size} viewBox="0 0 16 16" {...stroke} aria-hidden="true"><path d="M3.5 8.5 L6.5 11.5 L12.5 4.5" /></svg>
)
export const CrossIcon = ({ size = 12 }: { size?: number }) => (
  <svg width={size} height={size} viewBox="0 0 16 16" {...stroke} aria-hidden="true"><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)
export const WarnIcon = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>
)

const NARROW = '(max-width: 760px)'
function useNarrow(): boolean {
  return useSyncExternalStore(
    (fn) => { const m = window.matchMedia(NARROW); m.addEventListener('change', fn); return () => m.removeEventListener('change', fn) },
    () => window.matchMedia(NARROW).matches,
  )
}

export type RailStep = { title: string; hint: string; state: 'todo' | 'current' | 'done' | 'failed'; tone?: 'ok' | 'acc' | 'faint' | 'warn' }

/** The page frame of sign-in and setup: brand and steps on the side, the step on the right. */
export function Frame({ subtitle, steps, foot, children }: { subtitle: string; steps?: RailStep[]; foot?: ReactNode; children: ReactNode }) {
  const theme = useSystemTheme()
  const narrow = useNarrow()
  return (
    <div className={`seal-app seal seal-${theme} onb${narrow ? ' is-slim' : ''}`}>
      <div className="onb-rail">
        <div className="onb-brand">
          <Logo theme={theme} size={40} />
          <div><div className="t-head">Seal Harness</div><div className="hint">{subtitle}</div></div>
        </div>
        {steps ? <StepList steps={steps} /> : null}
      </div>
      <main className="onb-main">
        <div className="onb-scroll">{children}</div>
        {foot ? <div className="onb-foot">{foot}</div> : null}
      </main>
    </div>
  )
}

function StepList({ steps }: { steps: RailStep[] }) {
  return (
    <ol className="onb-steps" aria-label="Setup steps" style={{ listStyle: 'none', padding: 0 }}>
      {steps.map((s, i) => (
        <li key={s.title} className={`onb-step${s.state === 'todo' ? '' : ` is-${s.state}`}`} aria-current={s.state === 'current' ? 'step' : undefined}>
          <span className="onb-num">{s.state === 'done' ? <CheckIcon /> : s.state === 'failed' ? <CrossIcon /> : i + 1}</span>
          <div>
            <div className="t-label">{s.title}</div>
            <div className={`hint ${s.tone ?? (s.state === 'done' ? 'ok' : s.state === 'current' ? 'acc' : 'faint')}`}>{s.hint}</div>
          </div>
        </li>
      ))}
    </ol>
  )
}

/** Eyebrow, optional four-part progress bar, title and one paragraph. The title takes focus when the step opens. */
export function Heading({ eyebrow, progress, title, children, eyebrowTone }: {
  eyebrow: string
  progress?: ('on' | 'bad' | 'off')[]
  title: string
  children?: ReactNode
  eyebrowTone?: 'ok'
}) {
  const ref = useRef<HTMLHeadingElement>(null)
  useEffect(() => { ref.current?.focus() }, [title])
  return (
    <>
      <div className="row-16">
        <span className={`t-eyebrow${eyebrowTone ? ` ${eyebrowTone}` : ''}`}>{eyebrow}</span>
        {progress ? (
          <div className="onb-progress" aria-hidden="true">
            {progress.map((p, i) => <span key={i} className={p === 'off' ? undefined : `is-${p}`} />)}
          </div>
        ) : null}
      </div>
      <h1 ref={ref} tabIndex={-1} className="t-title" style={{ marginTop: 12, outline: 'none' }}>{title}</h1>
      {children ? <p className="t-body muted measure" style={{ marginTop: 16 }}>{children}</p> : null}
    </>
  )
}

/** One collapsed "Technical details" row with a plain one-line summary. */
export function Details({ summary, lines, inCard }: { summary: string; lines: string[]; inCard?: boolean }) {
  const [open, setOpen] = useState(false)
  return (
    <>
      <button type="button" className={`details${inCard ? ' in-card' : ''}`} aria-expanded={open} onClick={() => setOpen(!open)}>
        {open ? <ChevronDown /> : <ChevronRight />}
        <span className="strong nowrap">Technical details</span>
        <span className="muted wrap">{summary}</span>
      </button>
      {open ? <div className="log">{lines.map((l) => <div key={l}>{l}</div>)}</div> : null}
    </>
  )
}

/** A failure: what happened in plain words, what to try, and the next action. */
export function FailCard({ title, meta, children, details, actions }: {
  title: string
  meta?: ReactNode
  children: ReactNode
  details?: { summary: string; lines: string[] }
  actions?: ReactNode
}) {
  return (
    <div className="fail" role="alert">
      <div className="fail-head">
        <span className="mark mark-bad"><CrossIcon /></span>
        <span className="t-head">{title}</span>
        {meta ? <span className="muted push">{meta}</span> : null}
      </div>
      <div className="fail-body">{children}</div>
      {details ? <Details inCard {...details} /> : null}
      {actions ? <div className="fail-actions">{actions}</div> : null}
    </div>
  )
}

export function Notice({ title, children, live }: { title: string; children: ReactNode; live?: boolean }) {
  return (
    <div className="notice" role={live ? 'status' : undefined}>
      <span className="warn" style={{ display: 'flex', alignItems: 'center', height: 20, flexShrink: 0 }}><WarnIcon /></span>
      <div className="col grow">
        <div className="t-label">{title}</div>
        {children}
      </div>
    </div>
  )
}

export function Tries({ children, start }: { children: ReactNode; start?: number }) {
  return (
    <>
      {start === undefined ? <div className="t-label" style={{ marginTop: 8 }}>What to try</div> : null}
      <ol start={start}>{children}</ol>
    </>
  )
}

/** A terminal command with a Copy button. */
export function CopyCommand({ command }: { command: string }) {
  const [copied, setCopied] = useState<boolean | null>(null)
  return (
    <div className="card row" style={{ margin: '4px 0', padding: '4px 4px 4px 12px', background: 'var(--sunken)' }}>
      <span className="mono grow">{command}</span>
      <span className="hint" aria-live="polite">{copied === true ? 'Copied' : copied === false ? 'Select and copy it by hand' : ''}</span>
      <button type="button" className="btn btn-xs" onClick={() => void copyText(command).then(setCopied)}>Copy command</button>
    </div>
  )
}

/** A busy main button: disabled, with a spinner and what is happening. */
export function BusyLabel({ busy, idle, working }: { busy: boolean; idle: string; working: string }) {
  return busy ? <><span className="spin" aria-hidden="true" />{working}</> : <>{idle}</>
}

/** A local clock time, "14:02". */
export const clockTime = (ms: number): string =>
  new Date(ms).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })
