import { createElement, type ComponentProps, type ReactNode } from 'react'
import { vi } from 'vitest'
import { createFakePorts } from '../../core/connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../../core/ports'
import { PortsProvider } from '../bind/core'

/** jsdom has no matchMedia; the setup pages ask it for theme and width. */
export function stubMatchMedia(): void {
  vi.stubGlobal('matchMedia', (query: string) => ({
    matches: false, media: query, addEventListener: () => {}, removeEventListener: () => {},
  }))
}

/** Fake ports whose HTTP answers come from `route`; `null` never answers. */
export function portsAnswering(route: (req: HttpRequest) => HttpResponse | null) {
  const fake = createFakePorts()
  const seen: HttpRequest[] = []
  fake.ports.http = (req) => {
    seen.push(req)
    const res = route(req)
    return res ? Promise.resolve(res) : new Promise(() => {})
  }
  return { ...fake, seen }
}

/** Renders inside fake ports, for pages that read this browser's choices (the theme). */
export function withPorts({ children }: { children: ReactNode }) {
  const props: ComponentProps<typeof PortsProvider> = { ports: createFakePorts().ports, children }
  return createElement(PortsProvider, props)
}
