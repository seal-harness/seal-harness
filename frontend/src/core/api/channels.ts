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

const path = (id: string) => `/api/channels/${encodeURIComponent(id)}`

/** The parts of a channel that can be changed; a part left out stays as it is. The kind can't change. */
export type ChannelChange = Partial<{ label: string; account: string; token: string; textChunkLimit: number; allowFrom: string[] }>

function wireChange(c: ChannelChange): Record<string, unknown> {
  const out: Record<string, unknown> = {}
  if (c.label !== undefined) out.label = c.label
  if (c.account !== undefined) out.account = c.account
  if (c.token !== undefined) out.token = c.token
  if (c.textChunkLimit !== undefined) out.text_chunk_limit = c.textChunkLimit
  if (c.allowFrom !== undefined) out.allow_from = c.allowFrom
  return out
}

/** Change some parts of a channel. A token, when given, replaces the stored one in the vault. */
export const updateChannel = (ports: Ports, id: string, change: ChannelChange): Promise<Result<Channel>> =>
  request(ports, { method: 'PUT', path: path(id), body: wireChange(change) }, channel)

/** A new channel. The token (Telegram) is stored in the vault; `allowFrom` left out lets anyone write. */
export type NewChannel = { id: string; kind: string; label: string; account?: string; token?: string; textChunkLimit?: number; allowFrom?: string[] }

export const createChannel = (ports: Ports, n: NewChannel): Promise<Result<Channel>> =>
  request(ports, {
    method: 'POST',
    path: '/api/channels',
    body: {
      id: n.id,
      kind: n.kind,
      label: n.label,
      ...(n.account !== undefined ? { account: n.account } : {}),
      ...(n.token !== undefined ? { token: n.token } : {}),
      ...(n.textChunkLimit !== undefined ? { text_chunk_limit: n.textChunkLimit } : {}),
      ...(n.allowFrom !== undefined ? { allow_from: n.allowFrom } : {}),
    },
  }, channel)

/** Remove a channel and its stored token. */
export const deleteChannel = (ports: Ports, id: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: path(id) }, () => null)
