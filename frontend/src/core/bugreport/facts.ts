/**
 * What a bug report says about the capture it came from.
 *
 * `page` is a pathname only — never a host, a query or a fragment: a fragment
 * can carry an enrolment token (`ui/platform/enrolLink.ts:10`) and `/files`
 * keeps a host path in its query (`core/routes.ts:60-69`).
 */
export type CaptureFacts = {
  page: string
  /** When the capture started, ms since the epoch (`ports.clock.now()`). */
  at: number
  /** The browser's own user-agent string. */
  browser: string
  window: { width: number; height: number; dpr: number; screenWidth: number; screenHeight: number }
}

/** A capture that produced something. Nothing captured is `null`, which is `bugReport`'s. */
export type Artifact =
  | { kind: 'image'; bytes: Blob; type: string; width: number; height: number }
  | { kind: 'video'; bytes: Blob; type: string; ms: number }

/** "1440 × 900 at 2× (screen 1728 × 1117)" */
export function windowText(w: CaptureFacts['window']): string {
  return `${w.width} × ${w.height} at ${w.dpr}× (screen ${w.screenWidth} × ${w.screenHeight})`
}

/** "1240 × 480 pixels" for an image, "6 seconds" for a recording. */
export function artifactText(a: Artifact): string {
  if (a.kind === 'image') return `${a.width} × ${a.height} pixels`
  const secs = Math.round(a.ms / 1000)
  return `${secs} ${secs === 1 ? 'second' : 'seconds'}`
}
