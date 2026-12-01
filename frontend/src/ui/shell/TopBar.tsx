import { useRef, useState } from 'react'
import type { Route } from '../../core/routes'
import { format, sessionsReturn, showsSessions } from '../../core/routes'
import { WarnTriangle } from '../kit/icons'
import { Logo } from '../kit/Logo'
import { HealthButton } from '../health/HealthButton'
import { useAccess } from './access'
import { useLayout } from './layout'
import { navigate } from './router'

const AREAS: { label: string; route: Route; matches: Route['page'][] }[] = [
  { label: 'Sessions', route: { page: 'start' }, matches: ['start', 'session', 'fork', 'harness', 'tab'] },
  { label: 'Files', route: { page: 'files' }, matches: ['files'] },
  { label: 'Machines', route: { page: 'machines' }, matches: ['machines'] },
  { label: 'Settings', route: { page: 'settings' }, matches: ['settings', 'automation'] },
]

const Lines = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M2 4 H14 M2 8 H14 M2 12 H14" /></svg>
)

/** In a narrow window the session list opens over the page from here. */
function SessionListButton() {
  const layout = useLayout()
  return (
    <button type="button" className="btn btn-sm" aria-expanded={layout.railOpen} onClick={layout.railOpen ? layout.hideRail : layout.showRail}>
      <Lines />Session list
    </button>
  )
}

/** The app's version, as the package names it. */
const VERSION = 'v0.1.0'

const OPEN_WARNING = 'Anyone who can reach this address has full control of every session. Add a passkey in Settings, Access to turn protection on.'

/** On every page while passkey protection is off; opens the Access settings. */
function AccessOff() {
  const to: Route = { page: 'settings', section: 'access' }
  return (
    <a href={format(to)} className="access-off" title={OPEN_WARNING} aria-label={`Access control is off. ${OPEN_WARNING}`}
      onClick={(e) => { e.preventDefault(); navigate(to) }}>
      <WarnTriangle /><span className="clip">Access control is off</span>
    </a>
  )
}

/** Ends this browser's sign-in, then loads the page again, which shows the sign-in screen. */
function SignOut({ signOut }: { signOut: NonNullable<ReturnType<typeof useAccess>['signOut']> }) {
  const [state, setState] = useState<'idle' | 'busy' | 'failed'>('idle')
  const out = async () => {
    setState('busy')
    const r = await signOut()
    if (r.ok) window.location.reload()
    else setState('failed')
  }
  return (
    <button type="button" className="btn btn-sm sign-out" disabled={state === 'busy'}
      title={state === 'failed' ? 'Not signed out: Seal refused or did not answer. Try again.' : 'Sign out of this browser. Sessions keep running.'}
      onClick={() => void out()}>
      {state === 'busy' ? 'Signing out…' : state === 'failed' ? 'Sign out failed, try again' : 'Sign out'}
    </button>
  )
}

export function TopBar({ route, theme }: { route: Route; theme: 'light' | 'dark' }) {
  const { narrow } = useLayout()
  const access = useAccess()
  // Sessions leads back to the session open last, as long as this page lives.
  const sessions = useRef<Route>({ page: 'start' })
  sessions.current = sessionsReturn(sessions.current, route)
  const brand = (
    <div className="brand"><Logo theme={theme} />Seal Harness{narrow ? null : <span className="t-meta brand-version">{VERSION}</span>}</div>
  )
  const signOut = access.signOut ? <SignOut signOut={access.signOut} /> : null
  return (
    <header className="topbar">
      {narrow ? (
        <div className="topbar-line">
          {showsSessions(route) ? <SessionListButton /> : null}
          {brand}
          <span className="push">{access.open ? <AccessOff /> : null}<HealthButton /></span>
        </div>
      ) : brand}
      <nav className="nav" aria-label="Main">
        {AREAS.map((a) => {
          const active = a.matches.includes(route.page)
          const to = a.label === 'Sessions' ? sessions.current : a.route
          return (
            <a
              key={a.label}
              href={format(to)}
              className={active ? 'nav-item is-active' : 'nav-item'}
              aria-current={active ? 'page' : undefined}
              onClick={(e) => { e.preventDefault(); navigate(to) }}
            >
              {a.label}
            </a>
          )
        })}
      </nav>
      {narrow ? signOut : (
        <>
          <HealthButton />
          {access.open ? <AccessOff /> : null}
          {signOut ? <span className="push">{signOut}</span> : null}
        </>
      )}
    </header>
  )
}
