import type { AnchorHTMLAttributes, MouseEvent } from 'react'
import { format, type Route } from '../../core/routes'
import { navigate } from '../shell/router'

/**
 * A click the app handles itself: the main button, no modifier, not taken
 * already. Any other click (Ctrl, Cmd, Shift, Alt, the middle button) opens
 * the link the browser's way, in a new tab or window.
 */
export const plainClick = (e: MouseEvent): boolean =>
  e.button === 0 && !e.ctrlKey && !e.metaKey && !e.shiftKey && !e.altKey && !e.defaultPrevented

/**
 * The `href` and click handler of a link to `to`: a plain click goes there in
 * the app (or runs `onPlain` instead), every other click is the browser's.
 */
export function appLink(to: Route, onPlain: () => void = () => navigate(to)) {
  return {
    href: format(to),
    onClick: (e: MouseEvent) => {
      if (!plainClick(e)) return
      e.preventDefault()
      onPlain()
    },
  }
}

type Props = Omit<AnchorHTMLAttributes<HTMLAnchorElement>, 'href'> & {
  to: Route
  /** What a plain click does instead of going to `to`, such as keeping a draft first. */
  onNavigate?: () => void
}

/**
 * A place in the app as a real link: Ctrl or Cmd click, the middle button and
 * "Open in new tab" work, and a plain click stays in the page without a reload.
 */
export function AppLink({ to, onNavigate, onClick, children, ...rest }: Props) {
  const link = appLink(to, onNavigate)
  return (
    <a
      {...rest}
      href={link.href}
      onClick={(e) => {
        onClick?.(e)
        link.onClick(e)
      }}
    >
      {children}
    </a>
  )
}
