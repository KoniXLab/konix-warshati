import type { ButtonHTMLAttributes, ReactNode } from 'react';
import { Icon } from './icons';
import { T, useI18n } from '../i18n';
import { usePhotoSrc } from './photo';

export type Tone = 'urgent' | 'ok' | 'wait' | 'info' | 'muted' | 'gold' | 'sky' | 'rose';

export function Button({ variant, size, className, icon, children, ...rest }:
  ButtonHTMLAttributes<HTMLButtonElement> & {
    variant?: 'gold' | 'primary' | 'danger' | 'ghost';
    size?: 'lg' | 'sm';
    icon?: string;
  }) {
  const cls = ['gm-btn',
    variant === 'gold' ? 'gm-btn--gold'
      : variant === 'primary' ? 'gm-btn--navy'
      : variant === 'danger' ? 'gm-btn--danger'
      : variant === 'ghost' ? 'gm-btn--ghost' : 'gm-btn--default',
    size === 'lg' && 'gm-btn--lg',
    size === 'sm' && 'gm-btn--sm',
    className].filter(Boolean).join(' ');
  return <button className={cls} {...rest}>
    {icon && <Icon name={icon} size={size === 'sm' ? 15 : 17} />}{children}
  </button>;
}

export function IconButton({ label, className, children, ...rest }:
  ButtonHTMLAttributes<HTMLButtonElement> & { label: string }) {
  return (
    <button className={`gm-btn gm-btn--default gm-btn--icon ${className ?? ''}`}
      aria-label={label} title={label} {...rest}>
      {children ?? <Icon name="sliders" size={18} />}
    </button>
  );
}

/** Large dashboard action: clean card with tinted icon tile and arrow. */
const BIG_TONES = { blue: 'blue', gold: 'gold', green: 'green', purple: 'purple' } as const;
export function BigActionButton({ icon, title, subtitle, color = 'blue', onClick }: {
  icon: string; title: string; subtitle?: string;
  color?: keyof typeof BIG_TONES; onClick?: () => void;
}) {
  return (
    <button type="button" onClick={onClick} className={`gm-action gm-action--${BIG_TONES[color]}`}>
      <span className="gm-action__icon" aria-hidden><Icon name={icon} /></span>
      <span className="gm-action__text">
        <span className="gm-action__title">{title}</span>
        {subtitle && <span className="gm-action__sub">{subtitle}</span>}
      </span>
      <Icon name="arrow-right" size={18} className="gm-action__arrow" />
    </button>
  );
}

export function Card({ title, children }: { title?: string; children: ReactNode }) {
  return (
    <div className="gm-card">
      <div className="gm-card__body">
        {title && <div className="gm-card__title">{title}</div>}
        {children}
      </div>
    </div>
  );
}

/** Label/value row. Repeated in statements, invoices, files, dashboard cards. */
export function InfoRow({ label, children }: { label: ReactNode; children: ReactNode }) {
  return <div className="gm-row"><span>{label}</span><b>{children}</b></div>;
}

export function Badge({ tone = 'muted', children }: { tone?: Tone; children: ReactNode }) {
  return <span className={`gm-badge gm-badge--${tone}`}>{children}</span>;
}

/** Status text always travels with its tone; never colour alone. */
const STATUS_TONES: Record<string, Tone> = {
  urgent: 'urgent', absent: 'urgent', cancelled: 'urgent', no_show: 'urgent',
  ready: 'ok', delivered: 'ok', present: 'ok', completed: 'ok', paid: 'ok', approved: 'ok',
  booked: 'wait', waiting_part: 'rose', half_day: 'wait', draft: 'info',
  in_repair: 'wait', arrived: 'sky', open: 'info',
  postponed: 'gold', credited: 'gold',
  installed: 'ok', regular: 'gold',
  waiting_install: 'wait', to_order: 'urgent', walk_in: 'muted',
};
export function StatusBadge({ status, label }: { status: string; label: string }) {
  return <Badge tone={STATUS_TONES[status] ?? 'muted'}>{label}</Badge>;
}

/** Money in DZD, tabular numerals, negative in red, always LTR. */
export function Money({ value, currency = 'دج' }: { value: number; currency?: string }) {
  useI18n();
  const shownCurrency = T(currency);
  const neg = value < 0;
  const text = Math.abs(value).toLocaleString('fr-DZ', {
    minimumFractionDigits: Number.isInteger(value) ? 0 : 2, maximumFractionDigits: 2,
  });
  return (
    <span className={`gm-money${neg ? ' gm-money--neg' : ''}`}>
      {neg ? '-' : ''}{text} {shownCurrency}
    </span>
  );
}

export function StatCard({ title, value, currency, sub }: {
  title: string; value: number | string; currency?: string; sub?: ReactNode;
}) {
  useI18n();
  return (
    <div className="gm-stat">
      <div className="gm-stat__title">{title}</div>
      <div className="gm-stat__value">
        {typeof value === 'number'
          ? <span className="gm-stat__num">
              {value.toLocaleString('fr-DZ')}
              {currency && <small className="gm-stat__cur">{T(currency)}</small>}
            </span>
          : value}
      </div>
      {sub && <div className="gm-stat__sub">{sub}</div>}
    </div>
  );
}

export function ProgressBar({ percent }: { percent: number }) {
  const width = Math.min(100, Math.max(0, percent));
  return (
    <div className="gm-progress" role="progressbar" aria-valuenow={width} aria-valuemin={0} aria-valuemax={100}>
      <span style={{ width: `${width}%` }} />
    </div>
  );
}

export function Spinner() {
  return <span className="gm-spinner" role="status" aria-label={T('جارٍ التحميل')} />;
}

export function EmptyState({ icon = 'dot', text, action }: {
  icon?: string; text: string; action?: ReactNode;
}) {
  return (
    <div className="gm-empty">
      <div className="gm-empty__icon" aria-hidden><Icon name={icon} size={20} /></div>
      <div className="gm-empty__text">{text}</div>
      {action && <div className="gm-empty__action">{action}</div>}
    </div>
  );
}

export function AlertBanner({ tone = 'danger', children }: {
  tone?: 'danger' | 'warn' | 'info'; children: ReactNode;
}) {
  return <div role="alert" className={`gm-alert gm-alert--${tone}`}><span>{children}</span></div>;
}

export function Avatar({ name, photo }: { name: string; photo?: string | null }) {
  const src = usePhotoSrc(photo);
  return (
    <span className="gm-avatar" aria-hidden>
      {src
        ? <img src={src} alt="" />
        : <span>{name.trim().charAt(0)}</span>}
    </span>
  );
}

/** Worker name chips. Repeated on repair cards, assignment picker, worker file. */
export function WorkerChips({ workers, selected, onToggle }: {
  workers: { id: string; name: string }[];
  selected?: string[];
  onToggle?: (id: string) => void;
}) {
  return (
    <div className="gm-actions">
      {workers.map(w => {
        const on = selected?.includes(w.id);
        return onToggle
          ? <button key={w.id} type="button" aria-pressed={on}
              className={`gm-worker${on ? ' is-on' : ''}`}
              onClick={() => onToggle(w.id)}>{w.name}</button>
          : <span key={w.id} className="gm-worker">{w.name}</span>;
      })}
    </div>
  );
}
