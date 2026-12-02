import { fireEvent, render, screen } from '@testing-library/react'
import type { FailedMessage } from '../../core/drafts/sendAgain'
import type { ActionState } from '../../core/actions/runner'
import type { MessageRow as Row } from '../../core/transcript/messages'
import { FailureRow } from './FailureRow'

const row: Row = {
  kind: 'message', key: '5-turn-failure', entry: '5', from: 'seal', sender: 'Turn failed', at: '', model: null, tokens: null,
  text: '⚠ Turn failed — the reply broke off', streaming: false, failed: true,
}
const message: FailedMessage = { text: 'Rename the module', attachments: [] }

function setup(draft: boolean, missing: string[] = []) {
  const put: FailedMessage[] = []
  const sendAgain = { hasDraft: () => draft, put: (m: FailedMessage) => { put.push(m); return Promise.resolve(missing) } }
  render(<FailureRow row={row} message={message} sendAgain={sendAgain} />)
  return put
}

it('says what failed and that work already done stays', () => {
  render(<FailureRow row={row} message={null} sendAgain={null} />)
  const card = screen.getByRole('article', { name: 'Turn failed' })
  expect(card).toHaveTextContent('Turn failed — the reply broke off')
  expect(card).toHaveTextContent('The agent stopped partway. Commands it had already run and files it had already changed stay as they are.')
  expect(screen.queryByRole('button', { name: 'Send again' })).toBeNull()
})

it('Send again puts the message back in an empty box, and says nothing was sent', async () => {
  const put = setup(false)
  fireEvent.click(screen.getByRole('button', { name: 'Send again' }))
  expect(put).toEqual([message])
  expect(await screen.findByRole('status')).toHaveTextContent('Put back in the message box. Nothing was sent.')
})

it('asks before replacing a draft; Keep draft leaves it', () => {
  const put = setup(true)
  fireEvent.click(screen.getByRole('button', { name: 'Send again' }))
  expect(screen.getByText('The message box already has a draft. Replace it with this message?')).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Keep draft' }))
  expect(put).toEqual([])
  expect(screen.getByRole('button', { name: 'Send again' })).toBeInTheDocument()
})

it('replaces the draft only when asked to, and names files Seal no longer has', async () => {
  const put = setup(true, ['notes.txt'])
  fireEvent.click(screen.getByRole('button', { name: 'Send again' }))
  fireEvent.click(screen.getByRole('button', { name: 'Replace draft' }))
  expect(put).toEqual([message])
  expect(await screen.findByRole('status')).toHaveTextContent('Seal no longer has notes.txt, so it was not put back.')
})

describe('Continue', () => {
  function withContinue(opts: { message?: FailedMessage | null; result?: ActionState } = {}) {
    const sent: number[] = []
    const cont = { send: () => { sent.push(1); return Promise.resolve(opts.result ?? { phase: 'done' as const }) } }
    const sendAgain = { hasDraft: () => false, put: () => Promise.resolve([]) }
    render(<FailureRow row={row} message={opts.message === undefined ? message : opts.message} sendAgain={sendAgain} cont={cont} />)
    return sent
  }

  it('is the primary button, with Send again as the secondary one', () => {
    withContinue()
    const buttons = screen.getAllByRole('button').filter((b) => b.closest('.fail-actions'))
    expect(buttons.map((b) => b.textContent)).toEqual(['Continue', 'Send again'])
    expect(buttons[0]).toHaveClass('btn-primary')
    expect(buttons[1]).not.toHaveClass('btn-primary')
    expect(screen.getByText('Continue tells the agent to go on. Send again puts your message back in the box without sending it.')).toBeInTheDocument()
  })

  it('sends once when pressed, and says it was sent', async () => {
    const sent = withContinue()
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }))
    expect(sent).toEqual([1])
    expect(await screen.findByRole('status')).toHaveTextContent('Sent "continue".')
  })

  it('says when sending failed', async () => {
    withContinue({ result: { phase: 'failed', error: { kind: 'failed', message: 'Seal could not be reached.' } } })
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }))
    expect(await screen.findByRole('status')).toHaveTextContent('Not sent. Seal could not be reached.')
  })

  it('is offered even when the failed message is not known', () => {
    withContinue({ message: null })
    expect(screen.getByRole('button', { name: 'Continue' })).toHaveClass('btn-primary')
    expect(screen.queryByRole('button', { name: 'Send again' })).toBeNull()
  })

  it('is not offered where nothing can be sent', () => {
    render(<FailureRow row={row} message={message} sendAgain={null} cont={null} />)
    expect(screen.queryByRole('button', { name: 'Continue' })).toBeNull()
  })
})
