import { useEffect, useState } from 'react';

/**
 * Confirmation gate for every mutating action. Injecting a fault or moving
 * traffic is never one click. `requirePhrase` adds a typed confirmation for
 * deliberate risk decisions (e.g. accepting configuration drift).
 */

interface Props {
  open: boolean;
  title: string;
  body: string;
  details?: string[];
  confirmLabel: string;
  destructive?: boolean;
  busy?: boolean;
  requirePhrase?: string;
  onConfirm: () => void;
  onCancel: () => void;
}

export function ConfirmDialog({ open, title, body, details, confirmLabel, destructive, busy, requirePhrase, onConfirm, onCancel }: Props) {
  const [typed, setTyped] = useState('');
  useEffect(() => setTyped(''), [open, requirePhrase]);
  if (!open) return null;
  const phraseOk = !requirePhrase || typed.trim() === requirePhrase;
  return (
    <div
      className="modal-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label={title}
      onClick={(event) => {
        if (event.target === event.currentTarget && !busy) onCancel();
      }}
      onKeyDown={(event) => {
        if (event.key === 'Escape' && !busy) onCancel();
      }}
    >
      <div className="modal">
        <h3>{title}</h3>
        <p>{body}</p>
        {details?.length ? (
          <ul className="modal-details">
            {details.map((d) => (
              <li key={d}>{d}</li>
            ))}
          </ul>
        ) : null}
        {requirePhrase ? (
          <label className="modal-phrase">
            Type <code>{requirePhrase}</code> to confirm
            <input value={typed} onChange={(e) => setTyped(e.target.value)} disabled={busy} spellCheck={false} autoComplete="off" />
          </label>
        ) : null}
        <div className="modal-actions">
          <button className="btn ghost" onClick={onCancel} disabled={busy} autoFocus>
            Cancel
          </button>
          <button className={destructive ? 'btn danger' : 'btn primary'} onClick={onConfirm} disabled={busy || !phraseOk}>
            {busy ? <span className="spinner" /> : null}
            {confirmLabel}
          </button>
        </div>
      </div>
    </div>
  );
}
