import { createFakePorts } from '../../core/connection/fakePorts'
import { saveFileWith } from './FilesPanelSave'

function setup(answer: { status: number; headers?: Record<string, string>; text?: string }) {
  const fake = createFakePorts()
  fake.ports.httpFile = async (req) => {
    fake.requests.push(req)
    return { status: answer.status, headers: answer.headers ?? {}, bytes: new Blob([answer.text ?? 'bytes']) }
  }
  const saved: { name: string; bytes: Blob }[] = []
  const save = saveFileWith(fake.ports, (name, bytes) => saved.push({ name, bytes }))
  return { fake, saved, save }
}

it('asks the download route for the file and hands its bytes to the browser under its name', async () => {
  const { fake, saved, save } = setup({ status: 200 })
  expect(await save('/work/notes/a b.txt')).toEqual({ ok: true, value: { truncated: false } })
  expect(fake.requests.map((r) => r.path)).toEqual(['/api/files/download?path=%2Fwork%2Fnotes%2Fa%20b.txt'])
  expect(saved.map((s) => s.name)).toEqual(['a b.txt'])
  expect(await saved[0]!.bytes.text()).toBe('bytes')
})

it('names a cut-off file as partial', async () => {
  const { saved, save } = setup({ status: 200, headers: { 'x-truncated': 'true' } })
  expect(await save('/work/big.log')).toEqual({ ok: true, value: { truncated: true } })
  expect(saved.map((s) => s.name)).toEqual(['big.log.partial'])
})

it('saves nothing when the gateway refuses, and passes its reason on', async () => {
  const { saved, save } = setup({ status: 403, text: '{"error":"outside the workspace"}' })
  expect(await save('/etc/passwd')).toEqual({ ok: false, error: { kind: 'refused', status: 403, message: 'outside the workspace' } })
  expect(saved).toEqual([])
})
