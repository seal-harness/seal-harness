import type { CaptureFacts } from '../../core/bugreport/facts'

/**
 * Where and when a capture started, read from the page. The one place the
 * location, the user agent, the window and the screen are read for a report.
 *
 * `page` is `location.pathname` ONLY — never `href`, `search` or `hash`: a
 * fragment can carry an enrolment token (`ui/platform/enrolLink.ts:10`) and the
 * files page keeps a host path in its query (`core/routes.ts:60-69`).
 */
export function pageFacts(now: number): CaptureFacts {
  return {
    page: window.location.pathname,
    at: now,
    browser: navigator.userAgent,
    window: {
      width: window.innerWidth,
      height: window.innerHeight,
      dpr: window.devicePixelRatio,
      screenWidth: window.screen.width,
      screenHeight: window.screen.height,
    },
  }
}
