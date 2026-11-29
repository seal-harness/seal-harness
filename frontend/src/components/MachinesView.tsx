import { useEffect, useMemo, useRef, useState } from 'react'
import {
  createMachine,
  deleteMachine,
  fetchMachine,
  setDefaultMachine,
  updateMachine,
  useMachines,
} from '../hooks/useApi'
import type { MachineDetail, MachineSummary } from '../types'

// ── Helpers ─────────────────────────────────────────────────────────────

const labelStyle: React.CSSProperties = {
  fontSize: 12,
  fontWeight: 500,
  color: 'var(--text-muted)',
}

const inputStyle: React.CSSProperties = {
  fontSize: 14,
  padding: '6px 10px',
  backgroundColor: 'var(--bg-sunken)',
  border: '1px solid var(--border)',
  borderRadius: 'var(--radius-sm)',
  color: 'var(--text-primary)',
  outline: 'none',
  fontFamily: 'inherit',
  width: '100%',
}

function Row({
  label, htmlFor, children, hint,
}: { label: string; htmlFor: string; children: React.ReactNode; hint?: React.ReactNode }) {
  return (
    <div style={{ display: 'grid', gridTemplateColumns: '140px 1fr', alignItems: 'start', gap: 12 }}>
      {htmlFor ? (
        <label htmlFor={htmlFor} style={labelStyle}>{label}</label>
      ) : (
        <span style={labelStyle}>{label}</span>
      )}
      <div>
        {children}
        {hint && (
          <div style={{ fontSize: 11, color: 'var(--text-faint)', marginTop: 4 }}>{hint}</div>
        )}
      </div>
    </div>
  )
}

/** Client-side name validation mirroring the backend's `mkMachineName`:
 *  ASCII [A-Za-z0-9._-], 1–64 chars, not "local", not starting with "-"
 *  or ".". Returns an error message string, or null when valid. */
function validateName(name: string): string | null {
  if (!name || name.length === 0) return 'name is required'
  if (name.length > 64) return 'name must be at most 64 characters'
  if (!/^[A-Za-z0-9._-]+$/.test(name)) return 'name may only contain A–Z, a–z, 0–9, ., _, -'
  if (name === 'local') return 'name "local" is reserved'
  if (name.startsWith('-') || name.startsWith('.')) return 'name must not start with "-" or "."'
  return null
}

const restartNote = (
  <div style={{ fontSize: 12, color: 'var(--text-faint)', marginTop: 4 }}>
    Changes take effect on restart.
  </div>
)

// ── Component ───────────────────────────────────────────────────────────

/** The machines CRUD view. Lists every configured machine on the left
 *  (plus the implicit `local`), with a two-pane list + editor layout
 *  matching CronView. Creating POSTs /api/machines; editing PUTs
 *  /api/machines/:name; the trash button DELETEs; "Set as default" PUTs
 *  /api/machines/default. The `local` machine is read-only — it has no
 *  entry in machines.toml and cannot be edited or deleted. */
export function MachinesView() {
  const { machines, loaded, error, refresh } = useMachines()

  const [editing, setEditing] = useState<string | null>(null)
  const [creating, setCreating] = useState(false)
  const [name, setName] = useState('')
  const [host, setHost] = useState('')
  const [user, setUser] = useState('')
  const [port, setPort] = useState('')
  const [workspace, setWorkspace] = useState('')
  const [submitting, setSubmitting] = useState(false)
  const [formError, setFormError] = useState<string | null>(null)
  const [confirmingDelete, setConfirmingDelete] = useState(false)
  const [localSelected, setLocalSelected] = useState(false)

  const [detail, setDetail] = useState<MachineDetail | null>(null)

  const machinesRef = useRef(machines)
  machinesRef.current = machines

  // Fetch the detail when a (non-local) machine is selected for editing.
  useEffect(() => {
    if (editing && !creating && !localSelected) {
      fetchMachine(editing).then((d) => setDetail(d))
    } else {
      setDetail(null)
    }
  }, [editing, creating, localSelected])

  // Seed the form when the user picks a machine to edit, or clears for create.
  useEffect(() => {
    if (creating) {
      setName('')
      setHost('')
      setUser('')
      setPort('')
      setWorkspace('')
      setFormError(null)
    } else if (editing && !localSelected) {
      const m = machinesRef.current.find((x) => x.name === editing)
      if (m) {
        // Seed from the summary; the detail fetch will refine if it
        // arrives. The summary fields are present for all non-local
        // machines.
        setName(m.name)
        setHost(m.host ?? '')
        setUser(m.user ?? '')
        setPort(m.port != null ? String(m.port) : '')
        setWorkspace(m.workspace ?? '')
        setFormError(null)
      }
    } else if (localSelected) {
      setFormError(null)
    }
  }, [editing, creating, localSelected])

  // Re-seed the form from the fetched detail when it arrives. The summary
  // seeds the form immediately (so it is never blank), but the detail is
  // authoritative — it has the exact values the server stores. This runs
  // only when a detail arrives for the currently-edited machine.
  useEffect(() => {
    if (detail && editing === detail.name && !creating && !localSelected) {
      setHost(detail.host)
      setUser(detail.user)
      setPort(detail.port ? String(detail.port) : '')
      setWorkspace(detail.workspace)
    }
  }, [detail, editing, creating, localSelected])

  const sortedMachines = useMemo(() => {
    return [...machines].sort((a, b) => a.name.localeCompare(b.name))
  }, [machines])

  function selectMachine(m: MachineSummary) {
    if (m.is_local) {
      setLocalSelected(true)
      setEditing(null)
      setCreating(false)
      setConfirmingDelete(false)
    } else {
      setLocalSelected(false)
      setEditing(m.name)
      setCreating(false)
      setConfirmingDelete(false)
    }
  }

  function openCreate() {
    setCreating(true)
    setEditing(null)
    setLocalSelected(false)
    setConfirmingDelete(false)
  }

  function clearEditor() {
    setEditing(null)
    setCreating(false)
    setLocalSelected(false)
    setConfirmingDelete(false)
    setFormError(null)
  }

  async function handleSubmit() {
    setSubmitting(true)
    setFormError(null)
    if (creating) {
      // Validate the name client-side before hitting the server.
      const nameErr = validateName(name)
      if (nameErr) {
        setFormError(nameErr)
        setSubmitting(false)
        return
      }
      const input = {
        name,
        host,
        user,
        port: port ? Number(port) : undefined,
        workspace,
      }
      const res = await createMachine(input)
      if (res.ok) {
        setCreating(false)
        setEditing(res.machine.name)
        setLocalSelected(false)
        refresh()
      } else {
        setFormError(res.error)
      }
    } else if (editing) {
      const input = {
        host,
        user,
        port: port ? Number(port) : undefined,
        workspace,
      }
      const res = await updateMachine(editing, input)
      if (res.ok) {
        setDetail(res.machine)
        setFormError(null)
        refresh()
      } else {
        setFormError(res.error)
      }
    }
    setSubmitting(false)
  }

  async function handleDelete() {
    if (!editing) return
    await deleteMachine(editing)
    setConfirmingDelete(false)
    setEditing(null)
    refresh()
  }

  async function handleSetDefault() {
    if (!editing) return
    const ok = await setDefaultMachine(editing)
    if (ok) {
      setFormError(null)
      refresh()
    } else {
      setFormError('failed to set default machine')
    }
  }

  if (error && !loaded) {
    return <div style={{ padding: 20, color: 'var(--text-muted)' }}>Failed to load machines.</div>
  }

  // The local machine's summary, for the read-only detail pane.
  const localSummary = localSelected
    ? machines.find((m) => m.is_local) ?? null
    : null

  // Whether the currently-edited machine is the default.
  const editingIsDefault = editing
    ? (detail?.is_default ?? machines.find((m) => m.name === editing)?.is_default ?? false)
    : false

  return (
    <div style={{ display: 'flex', flex: 1, minHeight: 0 }}>
      {/* List pane */}
      <div style={{
        width: 280,
        borderRight: '1px solid var(--border)',
        overflowY: 'auto',
        flexShrink: 0,
      }}>
        <div style={{
          padding: '10px 12px',
          borderBottom: '1px solid var(--border)',
          display: 'flex',
          alignItems: 'center',
          justifyContent: 'space-between',
        }}>
          <span style={{ fontSize: 13, fontWeight: 600 }}>Machines</span>
          <button
            type="button"
            className="btn btn-ghost flex items-center justify-center"
            style={{ width: 22, height: 22, padding: 0, fontSize: 14, lineHeight: 1 }}
            onClick={openCreate}
            aria-label="New machine"
            title="New machine"
          >
            +
          </button>
        </div>
        {sortedMachines.length === 0 && loaded && (
          <div style={{ padding: 12, fontSize: 12, color: 'var(--text-faint)' }}>
            No machines configured.
          </div>
        )}
        {sortedMachines.map((m) => {
          const isActive = (editing === m.name && !creating) || (m.is_local && localSelected)
          return (
            <div
              key={m.name}
              onClick={() => selectMachine(m)}
              style={{
                padding: '8px 12px',
                cursor: 'pointer',
                borderBottom: '1px solid var(--border)',
                backgroundColor: isActive ? 'var(--bg-sunken)' : 'transparent',
              }}
            >
              <div style={{
                fontSize: 13,
                fontWeight: 500,
                color: 'var(--text-primary)',
                display: 'flex',
                alignItems: 'center',
                gap: 6,
              }}>
                {/* Status dot: green for selectable, warning for unusable. */}
                <span
                  data-status-dot={m.selectable ? 'ok' : 'warn'}
                  style={{
                    width: 9,
                    height: 9,
                    borderRadius: '50%',
                    flexShrink: 0,
                    backgroundColor: m.selectable ? 'var(--success)' : 'var(--needs-input)',
                    boxSizing: 'border-box',
                  }}
                />
                {m.name}
                {m.is_local && (
                  <span style={{ fontSize: 11, color: 'var(--text-muted)', fontWeight: 400 }}>
                    (local)
                  </span>
                )}
                {m.is_default && (
                  <span style={{
                    fontSize: 10,
                    fontWeight: 600,
                    color: 'var(--text-muted)',
                    backgroundColor: 'var(--bg-sunken)',
                    border: '1px solid var(--border)',
                    borderRadius: 'var(--radius-sm)',
                    padding: '1px 5px',
                    marginLeft: 2,
                  }}>
                    Default
                  </span>
                )}
              </div>
              <div style={{ fontSize: 11, color: 'var(--text-muted)', marginTop: 2 }}>
                {m.selectable
                  ? (m.summary ?? '')
                  : (m.reason ?? 'unusable')}
              </div>
            </div>
          )
        })}
      </div>

      {/* Editor pane */}
      <div style={{ flex: 1, overflowY: 'auto', padding: 20 }}>
        {/* Empty state */}
        {!editing && !creating && !localSelected && (
          <div style={{ color: 'var(--text-muted)', fontSize: 14 }}>
            Select a machine or create a new one.
          </div>
        )}

        {/* Local read-only detail */}
        {localSelected && localSummary && (
          <div style={{ maxWidth: 600, display: 'flex', flexDirection: 'column', gap: 16 }}>
            <h3 style={{ margin: 0, fontSize: 16 }}>
              {localSummary.name} (local)
            </h3>
            <Row label="Host" htmlFor="machine-local-host">
              <span style={{ fontSize: 14, color: 'var(--text-primary)' }}>this machine</span>
            </Row>
            <Row label="User" htmlFor="machine-local-user">
              <span style={{ fontSize: 14, color: 'var(--text-muted)' }}>—</span>
            </Row>
            <Row label="Port" htmlFor="machine-local-port">
              <span style={{ fontSize: 14, color: 'var(--text-muted)' }}>—</span>
            </Row>
            <Row label="Workspace" htmlFor="machine-local-workspace">
              <span style={{ fontSize: 14, color: 'var(--text-muted)' }}>—</span>
            </Row>
            {localSummary.is_default && (
              <div style={{ fontSize: 12, color: 'var(--text-muted)' }}>
                This is the default machine.
              </div>
            )}
            <button
              type="button"
              className="btn btn-ghost px-3 py-2 rounded-lg text-sm font-medium"
              onClick={clearEditor}
            >
              Close
            </button>
          </div>
        )}

        {/* Create / Edit form */}
        {(editing || creating) && (
          <div style={{ maxWidth: 600, display: 'flex', flexDirection: 'column', gap: 16 }}>
            <h3 style={{ margin: 0, fontSize: 16 }}>
              {creating ? 'New Machine' : `Edit Machine — ${editing}`}
            </h3>

            {formError && (
              <div style={{
                padding: '8px 12px',
                backgroundColor: 'var(--needs-input-bg)',
                border: '1px solid var(--needs-input)',
                borderRadius: 'var(--radius-sm)',
                fontSize: 13,
                color: 'var(--needs-input)',
              }}>
                {formError}
              </div>
            )}

            {creating ? (
              <Row label="Name" htmlFor="machine-name" hint="A–Z, a–z, 0–9, ., _, -. Not “local”.">
                <input
                  id="machine-name"
                  style={inputStyle}
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  placeholder="linux-builder"
                />
              </Row>
            ) : (
              <Row label="Name" htmlFor="machine-name-readonly">
                <span style={{ fontSize: 14, color: 'var(--text-primary)', fontWeight: 500 }}>
                  {editing}
                </span>
              </Row>
            )}

            <Row label="Host" htmlFor="machine-host">
              <input
                id="machine-host"
                style={inputStyle}
                value={host}
                onChange={(e) => setHost(e.target.value)}
                placeholder="builder.example.com"
              />
            </Row>

            <Row label="User" htmlFor="machine-user">
              <input
                id="machine-user"
                style={inputStyle}
                value={user}
                onChange={(e) => setUser(e.target.value)}
                placeholder="seal"
              />
            </Row>

            <Row label="Port" htmlFor="machine-port" hint="SSH port (defaults to 22 when empty).">
              <input
                id="machine-port"
                style={inputStyle}
                value={port}
                onChange={(e) => setPort(e.target.value)}
                placeholder="22"
                inputMode="numeric"
              />
            </Row>

            <Row label="Workspace" htmlFor="machine-workspace">
              <input
                id="machine-workspace"
                style={inputStyle}
                value={workspace}
                onChange={(e) => setWorkspace(e.target.value)}
                placeholder="/srv/seal/workspace"
              />
            </Row>

            {restartNote}

            {/* Action buttons */}
            <div style={{ display: 'flex', gap: 8, alignItems: 'center' }}>
              <button
                type="button"
                className="btn btn-primary px-3 py-2 rounded-lg text-sm font-medium"
                onClick={handleSubmit}
                disabled={submitting || !host || !user || !workspace || (creating && !name)}
                aria-label={creating ? 'Create machine' : 'Save machine'}
              >
                {submitting ? 'Saving…' : creating ? 'Create' : 'Save'}
              </button>

              {!creating && editing && !editingIsDefault && (
                <button
                  type="button"
                  className="btn btn-ghost px-3 py-2 rounded-lg text-sm font-medium"
                  onClick={handleSetDefault}
                  aria-label="Set as default"
                >
                  Set as default
                </button>
              )}

              {!creating && editing && (
                confirmingDelete ? (
                  <>
                    <span style={{ fontSize: 12, color: 'var(--text-muted)' }}>
                      Delete machine “{editing}”?
                    </span>
                    <button
                      type="button"
                      className="btn btn-danger-ghost px-3 py-2 rounded-lg text-sm font-medium"
                      onClick={handleDelete}
                    >
                      Yes, delete
                    </button>
                    <button
                      type="button"
                      className="btn btn-ghost px-3 py-2 rounded-lg text-sm font-medium"
                      onClick={() => setConfirmingDelete(false)}
                    >
                      Cancel
                    </button>
                  </>
                ) : (
                  <button
                    type="button"
                    className="btn btn-danger-ghost px-3 py-2 rounded-lg text-sm font-medium"
                    onClick={() => setConfirmingDelete(true)}
                  >
                    🗑 Delete
                  </button>
                )
              )}

              <button
                type="button"
                className="btn btn-ghost px-3 py-2 rounded-lg text-sm font-medium"
                onClick={clearEditor}
              >
                Cancel
              </button>
            </div>
          </div>
        )}
      </div>
    </div>
  )
}
