import { arr, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

// A channel's token is write-only: the gateway never returns it, and these
// calls send one at most once and keep nothing.

/**
 * One chat channel. `allowFrom` null means anyone may write; a list means
 * only those senders (Telegram ids, Signal numbers or ids). `authStatus`
 * says whether its credential is there: `configured`, `missing-credential`
 * or `vault-locked`.
 */
export type Channel = {
  id: string
  kind: string
  label: string | null
  account: string | null
  textChunkLimit: number | null
  allowFrom: string[] | null
  authStatus: string
}

export const channel: Decoder<Channel> = obj({
  id: str,
  kind: str,
  label: nullable(str),
  account: nullable(str),
  textChunkLimit: nullable(num),
  allowFrom: nullable(arr(str)),
  authStatus: str,
})

export const listChannels = (ports: Ports): Promise<Result<Channel[]>> =>
  request(ports, { method: 'GET', path: '/api/channels' }, arr(channel))
