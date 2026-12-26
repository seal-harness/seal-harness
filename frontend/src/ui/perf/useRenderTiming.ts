import { useLayoutEffect, useRef } from 'react'
import { perf } from '../../core/perf/perf'

/**
 * Times each drawing of a part for the performance panel: from the start of
 * its render to its commit (`render.<name>.commit`), and to the next drawn
 * frame (`render.<name>.paint`). `count`: how many items it showed. Called
 * last in the component, so the commit time takes in its other layout work.
 * While the panel is off it reads one flag per render.
 */
export function useRenderTiming(name: string, count: number): void {
  const started = useRef(0)
  started.current = perf.enabled() ? perf.now() : 0
  useLayoutEffect(() => {
    const t0 = started.current
    if (t0 === 0 || !perf.enabled()) return
    perf.record(`render.${name}.commit`, perf.now() - t0, count)
    const frame = requestAnimationFrame(() => perf.record(`render.${name}.paint`, perf.now() - t0, count))
    return () => cancelAnimationFrame(frame)
  })
}
