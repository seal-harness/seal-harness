import { useEffect, useRef } from 'react'
import { request } from '../core/api/client' // expect: no-restricted-imports
import type { Ports } from '../core/ports'

export function Polling({ ports, html }: { ports: Ports; html: string }) {
  const box = useRef<HTMLDivElement>(null)
  useEffect(() => {
    const id = setInterval(() => {}, 1000) // expect: no-restricted-globals
    const other = window.setInterval(() => {}, 1000) // expect: no-restricted-properties
    void fetch('/api/x') // expect: no-restricted-globals
    void ports.http({ method: 'GET', path: '/api/x' }) // expect: no-restricted-properties
    if (box.current) box.current.innerHTML = html // expect: no-restricted-properties
    // A one-off timer in the UI is allowed; repeating ones are not.
    const once = setTimeout(() => {}, 10)
    return () => { clearInterval(id); clearInterval(other); clearTimeout(once) }
  }, [ports, html])
  return (
    <div ref={box}>
      <div dangerouslySetInnerHTML={{ __html: html }} /> {/* expect: no-danger */}
      <div onClick={() => {}}>static</div> {/* expect: no-static-element-interactions, click-events-have-key-events */}
      <li onClick={() => {}}>item</li> {/* expect: no-noninteractive-element-interactions, click-events-have-key-events */}
      <div role="dialog" aria-label="d" onKeyDown={() => {}}>Escape closes</div>
      <button type="button" onClick={() => void request}>real control</button>
    </div>
  )
}
