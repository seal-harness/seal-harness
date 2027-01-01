import { useEffect, useMemo, useRef, useState } from 'react'
import type { Route } from '../../core/routes'
import { sessionsReturn, showsSessions } from '../../core/routes'
import { AppLink } from '../kit/AppLink'
import { WarnTriangle } from '../kit/icons'
import { Logo } from '../kit/Logo'
import { HealthButton } from '../health/HealthButton'
import { RecorderButton } from '../recording/RecorderButton'
import { RecorderNote } from '../recording/RecordingPreview'
import { useRecorder } from '../recording/context'
import { usePorts, useStore } from '../bind/core'
import { BugMenu, type BugChoice } from '../bug/BugMenu'
import { RegionSelect } from '../bugreport/RegionSelect'
import { ReportDialog } from '../bugreport/ReportDialog'
import { createActionRecord } from '../../core/bugreport/action'
import type { Artifact } from '../../core/bugreport/facts'
import { getVersion, type BuildInfo } from '../../core/api/version'
import { useAccess } from './access'
import { useLayout } from './layout'

const AREAS: { label: string; route: Route; matches: Route['page'][] }[] = [
  { label: 'Sessions', route: { page: 'start' }, matches: ['start', 'session', 'fork', 'child', 'harness', 'tab'] },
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
    <AppLink to={to} className="access-off" title={OPEN_WARNING} aria-label={`Access control is off. ${OPEN_WARNING}`}>
      <WarnTriangle /><span className="clip">Access control is off</span>
    </AppLink>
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
  const ports = usePorts()
  const { recorder, screenshot, address, facts } = useRecorder()
  const recState = useStore(recorder)
  const shotState = useStore(screenshot)
  const [action] = useState(() => createActionRecord())
  const bugRef = useRef<HTMLButtonElement>(null)
  const hadDialog = useRef(false)
  const last = useStore(action).last

  // The one request a report makes: the version row's source, read when the
  // dialog opens (not at mount), same-origin, carrying nothing of the capture.
  const ready = recState.s === 'ready' ? 'record' : shotState.s === 'ready' ? 'screenshot' : null
  const dialogFacts = ready === 'record' && recState.s === 'ready'
    ? recState.facts
    : ready === 'screenshot' && shotState.s === 'ready'
      ? shotState.facts
      : null

  // On every close — the report dialog dismissed, or a frozen frame cancelled — focus
  // returns to the bug icon that opened it: the control that had focus unmounts.
  const frozen = shotState.s === 'frozen'
  useEffect(() => {
    if (dialogFacts !== null || frozen) { hadDialog.current = true; return }
    if (hadDialog.current) { hadDialog.current = false; bugRef.current?.focus() }
  }, [dialogFacts, frozen])
  /** The build the dialog last received: the ready state it was read for, and the answer. */
  const [built, setBuilt] = useState<{ for: string; value: BuildInfo | null } | null>(null)
  useEffect(() => {
    if (ready === null) return
    const forKey = `${ready}:${dialogFacts?.at ?? 0}`
    let gone = false
    void getVersion(ports).then((r) => { if (!gone) setBuilt({ for: forKey, value: r.ok ? r.value : null }) })
    return () => { gone = true }
  }, [ready, dialogFacts?.at, ports])
  const build: BuildInfo | null | undefined = built !== null && built.for === `${ready ?? ''}:${dialogFacts?.at ?? 0}`
    ? built.value
    : undefined

  const pick = (choice: BugChoice) => {
    action.set(choice)
    const f = facts()
    if (choice === 'record') void recorder.start(f)
    else void screenshot.start(f)
  }
  const overlayUrl = useObjectUrl(shotState.s === 'frozen' ? shotState.frame.image : null)
  const artifact: Artifact | null = ready === 'record' && recState.s === 'ready'
    ? (recState.bytes && recState.bytes.size > 0
      ? { kind: 'video', bytes: recState.bytes, type: recState.type, ms: recState.ms }
      : null)
    : ready === 'screenshot' && shotState.s === 'ready'
      ? (shotState.image.size > 0
        ? { kind: 'image', bytes: shotState.image, type: shotState.image.type, width: shotState.width, height: shotState.height }
        : null)
      : null
  const { narrow } = useLayout()
  const access = useAccess()
  // Sessions leads back to the session open last, as long as this page lives.
  const sessions = useRef<Route>({ page: 'start' })
  sessions.current = sessionsReturn(sessions.current, route)
  const brand = (
    <div className="brand"><Logo theme={theme} />Seal Harness{narrow ? null : <span className="t-meta brand-version">{VERSION}</span>}</div>
  )
  // The recorder sits immediately left of Sign out in both layouts, and is there
  // when protection is off and Sign out is not (Done-when 1).
  const trailing = (
    <span className="push"><span className="row">
      {recState.s === 'recording' ? <RecorderButton /> : <BugMenu onPick={pick} buttonRef={bugRef} />}
      {access.signOut ? <SignOut signOut={access.signOut} /> : null}
    </span></span>
  )
  return (
    <>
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
            <AppLink
              key={a.label}
              to={to}
              className={active ? 'nav-item is-active' : 'nav-item'}
              aria-current={active ? 'page' : undefined}
            >
              {a.label}
            </AppLink>
          )
        })}
      </nav>
      {narrow ? trailing : (
        <>
          <HealthButton />
          {access.open ? <AccessOff /> : null}
          {trailing}
        </>
      )}
      </header>
      {/* The band is a sibling of the header, not a child of it: the wide bar is a
          52px flex row with no wrap (seal.css:180), so a full-width row inside it
          would clip itself and push the status items past the edge. */}
      <RecorderNote recorder={recorder} screenshot={screenshot} action={action} address={address} />
      {/* The frozen frame and the report dialog are modal, so they are opened here,
          above the page. */}
      {shotState.s === 'frozen' && overlayUrl ? (
        <RegionSelect
          frame={shotState.frame}
          url={overlayUrl}
          onSelect={(rect) => void screenshot.select(rect)}
          onCancel={() => screenshot.cancel()}
        />
      ) : null}
      {dialogFacts ? (
        <ReportDialog
          facts={dialogFacts}
          artifact={artifact}
          build={build}
          onSave={() => (last === 'screenshot' ? screenshot.save() : recorder.save())}
          onDiscard={() => { if (last === 'screenshot') screenshot.discard(); else recorder.discard() }}
          onClose={() => { if (last === 'screenshot') screenshot.discard(); else recorder.discard() }}
        />
      ) : null}
    </>
  )
}


/** An object URL for a frozen frame, revoked when it changes or the layer closes. */
function useObjectUrl(bytes: Blob | null): string | null {
  const url = useMemo(() => (bytes ? URL.createObjectURL(bytes) : null), [bytes])
  useEffect(() => () => { if (url) URL.revokeObjectURL(url) }, [url])
  return url
}
