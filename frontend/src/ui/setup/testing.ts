import { vi } from 'vitest'
import { createFakePorts } from '../../core/connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../../core/ports'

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
