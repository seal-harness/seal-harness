import type { PointerEvent, ReactNode } from 'react'

/** Shows the whole text as a tooltip only when the line cuts it off. */
function tipIfCut(e: PointerEvent<HTMLElement>) {
  const el = e.currentTarget
  const cut = el.scrollWidth > el.clientWidth || el.scrollHeight > el.clientHeight
  if (cut) el.title = el.textContent ?? ''
  else el.removeAttribute('title')
}

/** One row of a settings list. A title or second line that is cut off shows in full on hover. */
export function ItemRow({ title, meta, active, onOpen, children, mono }: {
  title: string
  meta?: string
  active: boolean
  onOpen: () => void
  children?: ReactNode
  mono?: boolean
}) {
  return (
    <button type="button" className={active ? 'lrow is-active' : 'lrow'} aria-current={active ? 'true' : undefined} onClick={onOpen}>
      <span className="row"><span className={mono ? 'mono strong clip' : 't-label clip'} onPointerEnter={tipIfCut}>{title}</span>{children}</span>
      {meta ? <span className="t-meta clip-2" onPointerEnter={tipIfCut}>{meta}</span> : null}
    </button>
  )
}
