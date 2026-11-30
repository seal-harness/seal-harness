export function SessionPage({ id }: { id: string }) {
  return (
    <main className="main" aria-label="Session">
      <p className="mono muted">{id}</p>
    </main>
  )
}
