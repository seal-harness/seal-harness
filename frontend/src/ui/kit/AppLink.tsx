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
 * What a link may contain without the link owning its clicks: a form control
 * always, and anything marked `data-owns-clicks` — the session rail puts that on
 * its status control, which sits inside a row's end anchor, so a click on it (or
 * on the padding of the menu it opens) belongs to the control. Following the
 * anchor would take the person to the session they were only marking.
 *
 * `a` is deliberately absent: an anchor cannot nest, so the anchor a click
 * reports is always the link itself, and that click is the link's. The opt-in
 * attribute rather than a bare `role="group"` keeps an unrelated group inside a
 * link from silently losing its navigation.
 */
const NESTED_CONTROL = 'button, input, select, textarea, [data-owns-clicks]'

/**
 * The `href` and click handler of a link to `to`: a plain click goes there in
 * the app (or runs `onPlain` instead), every other click is the browser's.
 */
export function appLink(to: Route, onPlain: () => void = () => navigate(to)) {
  return {
    href: format(to),
    onClick: (e: MouseEvent) => {
      if (!plainClick(e)) return
      // Cancel the default FIRST, so it is cancelled on both branches. The
      // order is load-bearing: a browser follows an anchor's `href` for a click
      // anywhere inside it, a nested `button` included (measured in Chromium and
      // WebKit), so returning early for a nested control without this line would
      // leave the browser to navigate the page — the very bug this branch
      // exists to prevent.
      e.preventDefault()
      // A click that belongs to a control nested inside the link is the
      // control's, not the link's, so the app must not navigate either.
      if (e.target instanceof Element && e.target.closest(NESTED_CONTROL)) return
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
