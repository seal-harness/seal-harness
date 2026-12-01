import { useState } from 'react'

const CHEVRON = { display: 'flex', transition: 'transform 120ms ease' }

/** A group heading in a settings list that folds its rows away; it shows how many there are. */
export function GroupHeading({ label, count, open, onToggle }: { label: string; count: number; open: boolean; onToggle: () => void }) {
  return (
    <button type="button" className="list-group" aria-expanded={open} onClick={onToggle}>
      <span style={{ ...CHEVRON, transform: open ? 'rotate(90deg)' : 'none' }} aria-hidden="true">
        <svg width="10" height="10" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2"><path d="M6 3 L11 8 L6 13" /></svg>
      </span>
      <span className="clip">{label}</span>
      <span className="push">{count}</span>
    </button>
  )
}

/** Which groups of a list are folded, for this page only. All start open. */
export function useFolded(): { folded: (label: string) => boolean; toggle: (label: string) => void } {
  const [set, setSet] = useState<ReadonlySet<string>>(() => new Set())
  return {
    folded: (label) => set.has(label),
    toggle: (label) => setSet((s) => {
      const next = new Set(s)
      if (next.has(label)) next.delete(label)
      else next.add(label)
      return next
    }),
  }
}
