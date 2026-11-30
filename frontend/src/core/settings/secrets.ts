import type { Result } from '../api/client'
import { addSecret, deleteSecret, listSecretNames, replaceSecret } from '../api/secrets'
import { reopenVault } from '../api/setup'
import type { Ports } from '../ports'
import { createItemList } from './list'
import { createSelection } from './selection'

/** A stored secret as this page knows it: only its name. */
export type SecretName = { name: string }

/** Why a name can't be used for a new secret, or null. */
export function secretNameProblem(name: string): string | null {
  if (!name.trim()) return 'Add a name and a value.'
  if (!/^[A-Za-z0-9_-]+$/.test(name.trim())) return 'A name uses only letters, digits, dashes and underscores.'
  return null
}

/**
 * The Secrets page. Values pass through `add` and `replace` once and are
 * never stored, drafted or kept by the page.
 */
export function createSecretsPage(ports: Ports) {
  const list = createItemList(async () => {
    const r = await listSecretNames(ports)
    return r.ok ? { ok: true as const, value: r.value.map((name) => ({ name })) } : r
  }, (s: SecretName) => s.name)
  const selection = createSelection(ports.tabStore, 'secrets')
  const exists = (name: string) => (list.get().data ?? []).some((s) => s.name === name)
  const afterWrite = async (name: string, r: Result<null>) => {
    if (r.ok || r.error.kind === 'unknown') await list.reload()
    if (r.ok) selection.choose({ kind: 'item', id: name })
    return r
  }
  return {
    list,
    selection,
    exists,
    replace: async (name: string, value: string) => afterWrite(name, await replaceSecret(ports, name, value)),
    /** Add a secret. A name that exists is replaced only when `replaceConfirmed`. */
    async add(name: string, value: string, replaceConfirmed = false): Promise<Result<null>> {
      const n = name.trim()
      const problem = secretNameProblem(n) ?? (value ? null : 'Add a name and a value.')
      if (problem) return { ok: false, error: { kind: 'refused', message: problem } }
      if (exists(n) && !replaceConfirmed) return { ok: false, error: { kind: 'refused', message: `A secret called ${n} already exists.` } }
      return afterWrite(n, await (exists(n) ? replaceSecret(ports, n, value) : addSecret(ports, n, value)))
    },
    /** Reopen a locked vault, then load the names again. */
    async reopenVault(): Promise<Result<unknown>> {
      const r = await reopenVault(ports)
      await list.reload()
      return r
    },
    async remove(name: string): Promise<Result<null>> {
      const r = await deleteSecret(ports, name)
      if (r.ok || r.error.kind === 'unknown') await list.reload()
      if (r.ok) selection.choose({ kind: 'none' })
      return r
    },
  }
}

export type SecretsPage = ReturnType<typeof createSecretsPage>
