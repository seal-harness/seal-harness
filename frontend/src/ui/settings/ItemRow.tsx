import type { ReactNode } from 'react'

/** One row of a settings list. */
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
      <span className="row"><span className={mono ? 'mono strong clip' : 't-label clip'}>{title}</span>{children}</span>
      {meta ? <span className="t-meta clip-2">{meta}</span> : null}
    </button>
  )
}
