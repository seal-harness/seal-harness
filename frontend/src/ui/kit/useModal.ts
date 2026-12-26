import { useEffect, type RefObject } from 'react'

/** Opens the browser's own modal dialog (the page behind goes inert, so focus stays inside) and focuses `first`. */
export function useModal(dialog: RefObject<HTMLDialogElement | null>, first: RefObject<HTMLElement | null>) {
  useEffect(() => {
    const d = dialog.current
    if (!d || d.open) return
    if (typeof d.showModal === 'function') d.showModal()
    else d.setAttribute('open', '')
    first.current?.focus()
  }, [dialog, first])
}
