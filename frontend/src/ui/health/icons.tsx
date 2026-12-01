const bold = { fill: 'none', stroke: 'currentColor', strokeWidth: 2.4, strokeLinecap: 'round', strokeLinejoin: 'round' } as const

export const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...bold} aria-hidden="true" style={{ flexShrink: 0 }}><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)
export const Check = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...bold} aria-hidden="true" style={{ flexShrink: 0 }}><path d="M3.5 8.5 L6.5 11.5 L12.5 4.5" /></svg>
)
export const Back = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0, transform: 'rotate(180deg)' }}><path d="M6 3 L11 8 L6 13" /></svg>
)
