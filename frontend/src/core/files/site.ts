/** TEMPORARY RED STUB — wrong values on purpose, so the assertions are seen to fail. */

export type SiteState =
  | { phase: 'idle' }
  | { phase: 'previewing'; root: string; url: string }
  | { phase: 'no-index'; root: string }

export const IDLE: SiteState = { phase: 'idle' }

export function siteUrl(root: string, rel: string): string {
  void root
  void rel
  return ''
}

export function startPreview(root: string, listing: { entries: { name: string }[]; truncated: boolean }): SiteState {
  void root
  void listing
  return IDLE
}
