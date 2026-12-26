import { useEffect, useState, type CSSProperties, type RefObject } from 'react'

/**
 * Where a combobox's list goes while it is open: fixed, just under the box,
 * at least as wide as the box, following it when the page scrolls or resizes.
 */
export function useListPlace(open: boolean, anchor: RefObject<HTMLElement | null>, minWidth = 280): CSSProperties | null {
  const [place, setPlace] = useState<CSSProperties | null>(null)
  useEffect(() => {
    if (!open) return
    const measure = () => {
      const r = anchor.current?.getBoundingClientRect()
      if (r) setPlace({ position: 'fixed', left: r.left, top: r.bottom + 4, minWidth: Math.max(r.width, minWidth) })
    }
    measure()
    window.addEventListener('scroll', measure, true)
    window.addEventListener('resize', measure)
    return () => { window.removeEventListener('scroll', measure, true); window.removeEventListener('resize', measure) }
  }, [open, anchor, minWidth])
  return place
}
