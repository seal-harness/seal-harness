import { arr } from '../decode'
import type { Ports } from '../ports'
import { openTab, type OpenTab } from '../wire/session'
import { request, type Result } from './client'

/** The open tabs right now. */
export const getTabs = (ports: Ports): Promise<Result<OpenTab[]>> =>
  request(ports, { method: 'GET', path: '/api/tabs' }, arr(openTab))

const post = (ports: Ports, index: number, what: string, body?: unknown): Promise<Result<unknown>> =>
  request(ports, { method: 'POST', path: `/api/tabs/${index}/${what}`, ...(body === undefined ? {} : { body }) }, (v) => v)

/** Take the tab out of the list; a harness keeps running. */
export const closeTab = (ports: Ports, index: number) => post(ports, index, 'close')

/** Take a dead (exited or orphaned) tab out of the list; its session stays. */
export const dismissTab = (ports: Ports, index: number) => post(ports, index, 'dismiss')

/** Say the outside change to the harness's window was seen, which clears "edited". */
export const acknowledgeTab = (ports: Ports, index: number) => post(ports, index, 'acknowledge')

/** Stop managing an adopted harness; its window and processes keep running. */
export const releaseHarness = (ports: Ports, index: number) => post(ports, index, 'release')

/**
 * End the harness's processes and archive its session. An adopted harness
 * is only destroyed with `confirmAdopted`, as Seal did not start it.
 */
export const destroyHarness = (ports: Ports, index: number, confirmAdopted: boolean) =>
  post(ports, index, 'destroy', { confirm_adopted: confirmAdopted })
