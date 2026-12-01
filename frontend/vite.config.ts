import type { IncomingMessage } from 'node:http'
import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'

// The dev server forwards /api, including the stream, to a running gateway.
// SEAL_ORIGIN is the address the gateway expects pages to come from.
const gateway = process.env.SEAL_GATEWAY ?? 'http://localhost:8080'
const origin = process.env.SEAL_ORIGIN ?? new URL(gateway).origin

// Only requests from the dev server's own page are given the gateway's
// origin. Any other Origin is passed on and meets the gateway's usual check.
function presentOwnPage(proxyReq: { setHeader(name: string, value: string): void }, req: IncomingMessage) {
  const from = req.headers.origin
  if (from && URL.canParse(from) && new URL(from).host === req.headers.host) {
    proxyReq.setHeader('origin', origin)
  }
}

export default defineConfig({
  plugins: [react()],
  build: {
    outDir: 'dist',
  },
  // A module worker, so its grammars load as files of their own.
  worker: { format: 'es' },
  server: {
    allowedHosts: [new URL(origin).hostname],
    proxy: {
      '/api': {
        target: gateway,
        ws: true,
        configure: (proxy) => {
          proxy.on('proxyReq', presentOwnPage)
          proxy.on('proxyReqWs', presentOwnPage)
        },
      },
    },
  },
})
