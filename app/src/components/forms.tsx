import { useState } from 'react';
import type { InputHTMLAttributes, ReactNode, SelectHTMLAttributes, TextareaHTMLAttributes } from 'react';
import { Icon } from './icons';
import { T } from '../i18n';
import { ResolvedPhoto } from './photo';

/** Label + control + hint/error. The single repeated form pattern in every screen. */
export function Field({ label, hint, error, children }: {
  label: string; hint?: string; error?: string; children: ReactNode;
}) {
  return (
    <div className="gm-field">
      <span className="gm-field__label">{label}</span>
      {children}
      {error ? <p className="gm-field__error">{error}</p>
        : hint ? <p className="gm-field__hint">{hint}</p> : null}
    </div>
  );
}

export function TextField({ label, hint, error, className, ...rest }:
  InputHTMLAttributes<HTMLInputElement> & { label: string; hint?: string; error?: string }) {
  return <Field label={label} hint={hint} error={error}>
    <input className={`gm-input${error ? ' is-error' : ''} ${className ?? ''}`} {...rest} />
  </Field>;
}

export function NumberField(props:
  InputHTMLAttributes<HTMLInputElement> & { label: string; hint?: string; error?: string }) {
  return <TextField type="number" inputMode="decimal" {...props} />;
}

export function DateField(props:
  InputHTMLAttributes<HTMLInputElement> & { label: string; hint?: string; error?: string }) {
  return <TextField type="date" {...props} />;
}

export function TimeField(props:
  InputHTMLAttributes<HTMLInputElement> & { label: string; hint?: string; error?: string }) {
  return <TextField type="time" {...props} />;
}

export function SelectField({ label, hint, error, options, className, ...rest }:
  SelectHTMLAttributes<HTMLSelectElement> & {
    label: string; hint?: string; error?: string;
    options: { value: string; label: string }[];
  }) {
  return <Field label={label} hint={hint} error={error}>
    <select className={`gm-select${error ? ' is-error' : ''} ${className ?? ''}`} {...rest}>
      {options.map(o => <option key={o.value} value={o.value}>{o.label}</option>)}
    </select>
  </Field>;
}

export function TextAreaField({ label, hint, error, className, ...rest }:
  TextareaHTMLAttributes<HTMLTextAreaElement> & { label: string; hint?: string; error?: string }) {
  return <Field label={label} hint={hint} error={error}>
    <textarea className={`gm-textarea ${className ?? ''}`} rows={3} {...rest} />
  </Field>;
}

export function SearchInput({ value, onChange, placeholder }: {
  value: string; onChange: (v: string) => void; placeholder: string;
}) {
  return (
    <label className="gm-search">
      <Icon name="search" size={17} />
      <input type="search" value={value} placeholder={placeholder}
        aria-label={placeholder}
        onChange={e => onChange(e.target.value)} />
    </label>
  );
}

/** Real switch row, as in settings and the TVA on/off choice. */
export function Switch({ label, checked, onChange }: {
  label: string; checked: boolean; onChange: (v: boolean) => void;
}) {
  return (
    <label className="gm-switch">
      <input type="checkbox" role="switch" checked={checked}
        onChange={e => onChange(e.target.checked)} />
      <span className="gm-switch__track" aria-hidden><span className="gm-switch__thumb" /></span>
      <span>{label}</span>
    </label>
  );
}

/** Two/three-way choice pill: TVA on/off, language, period, add-mode. */
export function SegmentedControl<T extends string>({ options, value, onChange }: {
  options: { value: T; label: string }[]; value: T; onChange: (v: T) => void;
}) {
  return (
    <span className="gm-segmented" role="tablist">
      {options.map(o => (
        <button key={o.value} type="button" role="tab" aria-selected={value === o.value}
          className={`gm-segmented__btn${value === o.value ? ' is-on' : ''}`}
          onClick={() => onChange(o.value)}>
          {o.label}
        </button>
      ))}
    </span>
  );
}

export function FormGrid({ children }: { children: ReactNode }) {
  return <div className="gm-form-grid">{children}</div>;
}

/** Select from the database with a + button beside it to add a new entry
    without leaving the form (customer/vehicle/supplier/part pickers). */
export function SelectAddField({ label, hint, error, options, addLabel, onAdd, className, ...rest }:
  SelectHTMLAttributes<HTMLSelectElement> & {
    label: string; hint?: string; error?: string;
    options: { value: string; label: string }[];
    addLabel: string; onAdd: () => void;
  }) {
  return <Field label={label} hint={hint} error={error}>
    <span className="gm-selectadd">
      <select className={`gm-select ${className ?? ''}`} {...rest}>
        {options.map(o => <option key={o.value} value={o.value}>{o.label}</option>)}
      </select>
      <button type="button" className="gm-btn gm-btn--gold" title={addLabel}
        aria-label={addLabel} onClick={onAdd}><Icon name="plus" size={17} /></button>
    </span>
  </Field>;
}

export interface PickedPhoto { file: File; preview: string; }

/** SHA-256 hex of a file, as register_attachment requires. */
export async function sha256Hex(file: File): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', await file.arrayBuffer());
  return [...new Uint8Array(digest)].map(b => b.toString(16).padStart(2, '0')).join('');
}

export const MAX_ATTACHMENT_BYTES = 25 * 1024 * 1024;
export const fmtFileSize = (bytes?: number | null) => {
  const n = Number(bytes ?? 0);
  if (!n) return '—';
  return n < 1024 ? `${n} B`
    : n < 1024 * 1024 ? `${(n / 1024).toFixed(0)} KB`
    : `${(n / (1024 * 1024)).toFixed(1)} MB`;
};
export const isImageFile = (mime?: string | null, name?: string | null) =>
  !!mime?.startsWith('image/')
  || /\.(png|jpe?g|webp|gif|svg|bmp)$/i.test(String(name ?? ''));
export const isPdfFile = (mime?: string | null, name?: string | null) =>
  mime === 'application/pdf' || /\.pdf$/i.test(String(name ?? ''));

/** File/photo picker: add several files, preview, remove.
    acceptAny = any file type (attachments); default stays images only
    (customer/vehicle photos). Original name/mime/size are shown;
    files over 25MB are refused with a clear message. */
export function PhotoGallery({ label, photos, onChange, acceptAny }: {
  label: string; photos: PickedPhoto[]; onChange: (p: PickedPhoto[]) => void;
  acceptAny?: boolean;
}) {
  const [error, setError] = useState('');
  return (
    <div className="gm-field">
      <span className="gm-field__label">{label}</span>
      <div className="gm-gallery">
        {photos.map((p, i) => (
          <span key={i} className="gm-thumb-wrap gm-file-tile"
            title={`${p.file.name} · ${p.file.type || '—'} · ${fmtFileSize(p.file.size)}`}>
            {isImageFile(p.file.type, p.file.name)
              ? <img className="gm-thumb" src={p.preview} alt={p.file.name} loading="lazy" />
              : <span className="gm-thumb gm-file-tile__icon">
                  <Icon name="file-text" size={26} />
                  <small>{isPdfFile(p.file.type, p.file.name) ? 'PDF'
                    : (p.file.name.split('.').pop() ?? '').toUpperCase().slice(0, 5)}</small>
                </span>}
            <span className="gm-file-tile__meta">
              <bdi dir="ltr">{p.file.name}</bdi>
              <small>{p.file.type || '—'} · {fmtFileSize(p.file.size)}</small>
            </span>
            <button type="button" className="rm" aria-label={T('حذف الصورة')}
              onClick={() => onChange(photos.filter((_, j) => j !== i))}>×</button>
          </span>
        ))}
        <label className="gm-thumb--add"
          title={acceptAny ? T('إضافة ملفات') : T('إضافة صور')}>
          +
          <input type="file" accept={acceptAny ? '*/*' : 'image/*'} multiple hidden
            onChange={e => {
              const files = [...(e.target.files ?? [])];
              const tooBig = files.filter(f => f.size > MAX_ATTACHMENT_BYTES);
              const ok = files.filter(f => f.size <= MAX_ATTACHMENT_BYTES);
              setError(tooBig.length
                ? T('الملف أكبر من 25MB: {0}', tooBig.map(f => f.name).join(', '))
                : '');
              onChange([...photos, ...ok.map(file =>
                ({ file, preview: URL.createObjectURL(file) }))]);
              e.target.value = '';
            }} />
        </label>
      </div>
      {error && <p className="gm-field__error">{error}</p>}
    </div>
  );
}

/** Read-only gallery of already-registered photos/files (job card). */
export function PhotoStrip({ photos, onOpen }: {
  photos: { id: string; file_path?: any; description?: string | null;
            mime_type?: string | null }[];
  onOpen?: (p: { id: string; file_path?: any; description?: string | null;
                  mime_type?: string | null }) => void;
}) {
  if (photos.length === 0) return <div className="gm-muted">{T('لا صور بعد')}</div>;
  return (
    <div className="gm-gallery">
      {photos.map(p => isImageFile(p.mime_type, p.file_path)
        ? <span key={p.id} onClick={onOpen ? () => onOpen(p) : undefined}
            style={onOpen ? { cursor: 'pointer' } : undefined}>
            <ResolvedPhoto className="gm-thumb" path={p.file_path}
              alt={p.description ?? p.file_path} title={p.description ?? p.file_path} />
          </span>
        : <button key={p.id} type="button" className="gm-thumb gm-file-tile__icon"
            title={p.description ?? p.file_path}
            onClick={onOpen ? () => onOpen(p) : undefined}>
            <Icon name="file-text" size={26} />
            <small>{isPdfFile(p.mime_type, p.file_path) ? 'PDF'
              : String(p.file_path ?? '').split('.').pop()?.toUpperCase().slice(0, 5)}</small>
          </button>)}
    </div>
  );
}
