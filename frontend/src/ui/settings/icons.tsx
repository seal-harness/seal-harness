const stroke = { fill: 'none', stroke: 'currentColor', strokeLinecap: 'round', strokeLinejoin: 'round' } as const

export const Plus = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...stroke} strokeWidth="2" aria-hidden="true"><path d="M8 3 V13 M3 8 H13" /></svg>
)
export const Cross = ({ size = 12 }: { size?: number }) => (
  <svg width={size} height={size} viewBox="0 0 16 16" {...stroke} strokeWidth="2.4" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)
export const Check = ({ size = 12 }: { size?: number }) => (
  <svg width={size} height={size} viewBox="0 0 16 16" {...stroke} strokeWidth="2.4" aria-hidden="true"><path d="M3.5 8.5 L6.5 11.5 L12.5 4.5" /></svg>
)
export const Warn = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M8 1.5 L15 14 H1 Z" /></svg>
)
export const ChevronLeft = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...stroke} strokeWidth="2" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M10 3 L5 8 L10 13" /></svg>
)
