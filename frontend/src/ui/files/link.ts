import type { MouseEvent } from 'react'
import { format, type Route } from '../../core/routes'
import { navigate } from '../shell/router'

/** A click the page handles itself: the main button, no modifier. Any other click opens the link the browser's way (a new tab, a window). */
export const plainClick = (e: MouseEvent): boolean => e.button === 0 && !e.ctrlKey && !e.metaKey && !e.shiftKey && !e.altKey

/** A Files page place as a real link: its address for a new tab or "copy link", a plain click stays on the page. */
export function filesLink(path: string, onPlain: () => void = () => navigate({ page: 'files', path })) {
  const route: Route = { page: 'files', path }
  return {
    href: format(route),
    onClick: (e: MouseEvent) => {
      if (!plainClick(e)) return
      e.preventDefault()
      onPlain()
    },
  }
}
