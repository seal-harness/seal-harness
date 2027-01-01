const stroke = { fill: 'none', stroke: 'currentColor', strokeWidth: 2, strokeLinecap: 'round', strokeLinejoin: 'round' } as const

export const ChevronRight = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...stroke} aria-hidden="true" style={{ flexShrink: 0 }}><path d="M6 3 L11 8 L6 13" /></svg>
)
export const ChevronDown = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...stroke} aria-hidden="true" style={{ flexShrink: 0 }}><path d="M3 6 L8 11 L13 6" /></svg>
)
export const IdleDot = () => (
  <svg width="10" height="10" viewBox="0 0 10 10" fill="none" stroke="currentColor" strokeWidth="1.5" aria-hidden="true"><circle cx="5" cy="5" r="4" /></svg>
)
export const WarnTriangle = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>
)
/** Something waits for the person's answer: the normal course of a session, not a warning. */
export const Question = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...stroke} aria-hidden="true" data-icon="question" style={{ flexShrink: 0 }}><path d="M4.5 5 a3.5 3.2 0 1 1 5.2 2.8 q-1.7 1 -1.7 2.4" /><path d="M8 13.8 V14" /></svg>
)
const bold = { ...stroke, strokeWidth: 2.4 } as const
export const Check = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...bold} aria-hidden="true" style={{ flexShrink: 0 }}><path d="M3.5 8.5 L6.5 11.5 L12.5 4.5" /></svg>
)
export const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...bold} aria-hidden="true" style={{ flexShrink: 0 }}><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)
export const ChevronLeft = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...stroke} aria-hidden="true" style={{ flexShrink: 0 }}><path d="M10 3 L5 8 L10 13" /></svg>
)
/** Branch a session from a point: a line splitting off another. */
export const Branch = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" data-icon="branch" style={{ flexShrink: 0 }}>
    <circle cx="5" cy="4" r="1.6" />
    <circle cx="5" cy="12" r="1.6" />
    <circle cx="11" cy="7" r="1.6" />
    <path d="M5 5.6 V10.4" />
    <path d="M5 8 q0 -2.4 4.4 -2.4" />
  </svg>
)
export const Magnifier = () => (
  <svg width="14" height="14" viewBox="0 0 16 16" {...stroke} aria-hidden="true" style={{ flexShrink: 0 }}><circle cx="7" cy="7" r="4.5" /><path d="M10.5 10.5 L14 14" /></svg>
)

/** Report a bug: a beetle's body, head and legs, at the kit's 12 px glyph size. */
export const Bug = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" {...stroke} aria-hidden="true" data-icon="bug" style={{ flexShrink: 0 }}>
    <ellipse cx="8" cy="9.5" rx="3.5" ry="4.5" />
    <path d="M8 5 V14.2" />
    <path d="M4.6 7.5 L2 6 M11.4 7.5 L14 6 M4.4 10.5 L2 11.5 M11.6 10.5 L14 11.5" />
    <path d="M6.2 5.2 Q8 3 9.8 5.2" />
  </svg>
)
