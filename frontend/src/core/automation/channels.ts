import type { Channel } from '../api/channels'
import { listChannels } from '../api/channels'
import type { Ports } from '../ports'
import { createItemList } from '../settings/list'
import { createSelection } from '../settings/selection'

const KINDS: Record<string, string> = { telegram: 'Telegram', signal: 'Signal' }

export const kindName = (kind: string): string => KINDS[kind] ?? kind

/** The name a channel is shown by, such as "Telegram: team bot". */
export const channelTitle = (c: Pick<Channel, 'kind' | 'label' | 'id'>): string => `${kindName(c.kind)}: ${c.label?.trim() || c.id}`

/** Who may write, in a few words. */
export function whoMayWrite(allowFrom: readonly string[] | null): string {
  if (allowFrom === null) return 'Anyone may write'
  if (allowFrom.length === 0) return 'Nobody may write yet'
  return allowFrom.length === 1 ? '1 person may write' : `${allowFrom.length} people may write`
}

/** The Channels page: the list and the chosen channel. Opening it only reads. */
export function createChannelsPage(ports: Ports) {
  const list = createItemList(() => listChannels(ports), (c: Channel) => c.id)
  const selection = createSelection(ports.tabStore, 'channels')
  return { list, selection }
}

export type ChannelsPage = ReturnType<typeof createChannelsPage>
