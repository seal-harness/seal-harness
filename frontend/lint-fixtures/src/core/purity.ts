import { useState } from 'react' // expect: no-restricted-imports
import { createRoot } from 'react-dom/client' // expect: no-restricted-imports
import { Button } from '../ui/kit/Button' // expect: no-restricted-imports
import { App } from '../app/main' // expect: no-restricted-imports
import { ChatArea } from '../components/ChatArea' // expect: no-restricted-imports
import { useSession } from '../hooks/useSession' // expect: no-restricted-imports
import { api } from '../lib/api' // expect: no-restricted-imports
import '../styles/app.css' // expect: no-restricted-imports
import { request, type Result } from './api/client' // expect: no-restricted-imports
import type { Ports } from './ports'

export const all = [useState, createRoot, Button, App, ChatArea, useSession, api, request]
export type R = Result<number>

export function browser(ports: Ports) {
  window.scrollTo(0, 0) // expect: no-restricted-globals
  document.title = 'x' // expect: no-restricted-globals
  void fetch('/api/health') // expect: no-restricted-globals
  const ws = new WebSocket('ws://x') // expect: no-restricted-globals
  const t = Date.now() // expect: no-restricted-properties
  setTimeout(() => ws.close(), 10) // expect: no-restricted-globals
  setInterval(() => ws.close(), 10) // expect: no-restricted-globals
  requestAnimationFrame(() => ws.close()) // expect: no-restricted-globals
  localStorage.setItem('k', String(t)) // expect: no-restricted-globals
  sessionStorage.setItem('k', 'v') // expect: no-restricted-globals
  globalThis.setTimeout(() => ws.close(), 10) // expect: no-restricted-properties
  void ports.http({ method: 'GET', path: '/api/x' }) // expect: no-restricted-properties
  ports.openSocket('ws://x') // expect: no-restricted-properties
  // Through the ports is the way:
  return ports.clock.now() + ports.clock.setTimer(5, () => {}).length
}
