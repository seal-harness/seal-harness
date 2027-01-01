import { createContext, useContext, useState, type ReactNode } from 'react'
import type { CaptureFacts } from '../../core/bugreport/facts'
import type { Ports } from '../../core/ports'
import { createRecorder, type Recorder } from '../../core/recording/recorder'
import { createScreenshot, type Screenshot } from '../../core/capture/screenshot'
import { browserScreenshot } from '../platform/screenshotDevice'
import { saveBytes } from '../platform/browserPorts'
import { browserRecording } from '../platform/recordingDevice'
import { pageFacts } from '../platform/pageFacts'
import { usePorts } from '../bind/core'

/** A recorder, this page's address, and the facts a capture starts with. */
export type RecorderEnv = {
  recorder: Recorder
  screenshot: Screenshot
  address: string
  /** Snapshot where and when a capture starts — read at the click, not at open. */
  facts(): CaptureFacts
}

const RecorderContext = createContext<RecorderEnv | null>(null)

const shared = new WeakMap<Ports, Recorder>()

/**
 * The one recorder for this app, made from the browser's device and the browser's
 * own save. Keyed on `Ports` the way `attachmentLimits` is, so a re-render — or a
 * resize that swaps the top bar between its wide and narrow markup — can never
 * start a second recorder and lose a recording in progress.
 *
 * This is the only file that names `browserRecording` and `saveBytes`; everything
 * above it sees a `Recorder`, which is what a test replaces.
 */
export function recorderFor(ports: Ports): Recorder {
  let r = shared.get(ports)
  if (!r) {
    r = createRecorder(browserRecording, { clock: ports.clock, save: saveBytes })
    shared.set(ports, r)
  }
  return r
}

const shots = new WeakMap<Ports, Screenshot>()

/** The one screenshot machine for this app, keyed on `Ports` as the recorder is. */
export function screenshotFor(ports: Ports): Screenshot {
  let s = shots.get(ports)
  if (!s) {
    s = createScreenshot(browserScreenshot, { save: saveBytes })
    shots.set(ports, s)
  }
  return s
}

/** Provides a recorder this app made, with this page's address. Used by `App()`. */
export function RecorderProvider({ children }: { children: ReactNode }) {
  const ports = usePorts()
  const [env] = useState<RecorderEnv>(() => ({
    recorder: recorderFor(ports),
    screenshot: screenshotFor(ports),
    address: window.location.origin,
    facts: () => pageFacts(ports.clock.now()),
  }))
  return <RecorderContext.Provider value={env}>{children}</RecorderContext.Provider>
}

/**
 * Provides a recorder the caller built — a fake device over a fake clock, in
 * tests. Separate from `RecorderProvider` because it must work with no `Ports`
 * at all: the point of the type is that the UI never needs them.
 */
export function InjectedRecorderProvider({ recorder, screenshot, address = 'https://seal.test', facts, children }: {
  recorder: Recorder
  /** Defaults to a stub over a fake device, so existing callers compile unchanged. */
  screenshot?: Screenshot
  address?: string
  /** Defaults to a stub: the injected provider must work with no `Ports` at all. */
  facts?: () => CaptureFacts
  children: ReactNode
}) {
  const [shot] = useState(() => screenshot ?? createScreenshot(stubDevice, { save: () => {} }))
  return (
    <RecorderContext.Provider value={{ recorder, screenshot: shot, address, facts: facts ?? stubFacts }}>
      {children}
    </RecorderContext.Provider>
  )
}

/** A device that never grabs: the injected provider's screenshot stub. */
const stubDevice = {
  support: () => 'ok' as const,
  grab: () => Promise.reject('dismissed' as const),
}

/** A fixed page for tests that do not care where they are; overridable with `facts`. */
export const stubFacts = (): CaptureFacts => ({
  page: '/',
  at: 0,
  browser: 'test-agent',
  window: { width: 800, height: 600, dpr: 1, screenWidth: 800, screenHeight: 600 },
})

export function useRecorder(): RecorderEnv {
  const env = useContext(RecorderContext)
  if (!env) throw new Error('useRecorder outside RecorderProvider')
  return env
}
