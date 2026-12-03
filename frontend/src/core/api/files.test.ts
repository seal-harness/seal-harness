import type { Ports } from '../ports'
import { getManifest, listFolder, readFileText } from './files'

it('listing a folder, reading a file and asking for a download manifest wait as long as the gateway takes, as before', async () => {
  const timers: number[] = []
  const ports = {
    clock: { now: () => 0, setTimer: (ms: number) => (timers.push(ms), () => {}) },
    http: async () => ({ status: 500, body: null }),
  } as unknown as Ports
  await listFolder(ports, '/srv')
  await readFileText(ports, '/srv/a')
  await getManifest(ports, '/srv/a')
  expect(timers).toEqual([])
})
