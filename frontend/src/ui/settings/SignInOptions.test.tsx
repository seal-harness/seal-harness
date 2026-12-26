import { render, screen } from '@testing-library/react'
import { SignInOptions } from './SignInOptions'

/** The rows as a person reads them, in the order they are offered. */
const rows = () => screen.getAllByRole('radio').map((r) => r.closest('label')?.querySelector('.strong')?.textContent)

it('offers the token first, named for what it is', () => {
  render(<SignInOptions id="s" value="deploy_key" onChange={() => {}} />)
  expect(rows()).toEqual(['Personal Access Token', 'Deploy key', 'Bot account'])
})

it('the sign-in a repository has is the one the list badge shows', () => {
  render(<SignInOptions id="s" value="pat" onChange={() => {}} />)
  const checked = screen.getAllByRole('radio').filter((r) => (r as HTMLInputElement).checked)
  expect(checked).toHaveLength(1)
  expect(checked[0]).toHaveAccessibleName(/^Personal Access Token/)
})

it('a limited set of kinds keeps the order the caller gives', () => {
  render(<SignInOptions id="s" value="pat" kinds={['machine_user', 'pat']} onChange={() => {}} />)
  expect(rows()).toEqual(['Bot account', 'Personal Access Token'])
})
