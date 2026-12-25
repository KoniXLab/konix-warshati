import type { ReactNode } from 'react';
import { Badge, Card, InfoRow, Money, ProgressBar, StatusBadge, WorkerChips } from './primitives';
import { T } from '../i18n';

/** One scheduled/current repair row: time, customer/vehicle, detail, status, actions.
    Repeated on dashboard queue, appointments list, current repairs. */
export function JobRow({ time, title, detail, status, statusLabel, actions, onOpen }: {
  time: string; title: string; detail?: string;
  status?: string; statusLabel?: string; actions?: ReactNode;
  onOpen?: () => void;
}) {
  return (
    <div className={`gm-job${onOpen ? ' gm-job--clickable' : ''}`}
      onClick={onOpen} role={onOpen ? 'button' : undefined}
      tabIndex={onOpen ? 0 : undefined}
      onKeyDown={onOpen ? e => {
        if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); onOpen(); }
      } : undefined}>
      <div className="gm-job__time"><div>{time}</div></div>
      <div className="gm-job__who"><b>{title}</b>{detail && <span>{detail}</span>}</div>
      {status && statusLabel && <StatusBadge status={status} label={statusLabel} />}
      {actions && <div className="gm-job__actions" onClick={e => e.stopPropagation()}>{actions}</div>}
    </div>
  );
}

/** Current-repair card: vehicle, status, workers, progress, remaining amount. */
export function RepairCard({ title, status, statusLabel, detail, meta, workers, progress, remaining, onOpen }: {
  title: string; status: string; statusLabel: string; detail?: string;
  /** Entry time / priority / waiting parts — content, not just size. */
  meta?: string[];
  workers: { id: string; name: string }[]; progress?: number; remaining?: number;
  onOpen?: () => void;
}) {
  return (
    <article className={`gm-repair${onOpen ? ' gm-repair--clickable' : ''}`}
      onClick={onOpen} role={onOpen ? 'button' : undefined}
      tabIndex={onOpen ? 0 : undefined}
      title={onOpen ? T('بطاقة المهمة') : undefined}
      onKeyDown={onOpen ? e => {
        if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); onOpen(); }
      } : undefined}>
      <div className="gm-repair__top">
        <h3 className="gm-repair__title">{title}</h3>
        <StatusBadge status={status} label={statusLabel} />
      </div>
      {detail && <div className="gm-repair__detail">{detail}</div>}
      {meta && meta.length > 0 && (
        <div className="gm-repair__meta">
          {meta.map((m, i) => <span key={i}>{m}</span>)}
        </div>
      )}
      {workers.length > 0 && <WorkerChips workers={workers} />}
      {progress !== undefined && <ProgressBar percent={progress} />}
      {remaining !== undefined && (
        <div className="gm-repair__foot">
          <span>{T('المتبقي')}</span>
          <Money value={remaining} />
        </div>
      )}
    </article>
  );
}

/** Worker monthly statement summary; mirrors api.close_worker_month output. */
export function WorkerStatementCard({ name, monthLabel, base, lateDeduction = 0,
  serviceEarnings = 0, overtimeAmount, bonuses, taken, remaining }: {
  name: string; monthLabel: string; base: number; lateDeduction?: number;
  serviceEarnings?: number; overtimeAmount: number; bonuses: number;
  taken: number; remaining: number;
}) {
  return (
    <Card title={T('كشف {0} — {1}', name, monthLabel)}>
      <InfoRow label={T('الأساسي المستحق')}><Money value={base} /></InfoRow>
      {lateDeduction > 0 &&
        <InfoRow label={T('خصم التأخر')}><Money value={-lateDeduction} /></InfoRow>}
      {serviceEarnings > 0 &&
        <InfoRow label={T('أرباح الخدمات')}><Money value={serviceEarnings} /></InfoRow>}
      {overtimeAmount > 0 &&
        <InfoRow label={T('ساعات إضافية')}><Money value={overtimeAmount} /></InfoRow>}
      {bonuses > 0 && <InfoRow label={T('مكافآت مستحقة')}><Money value={bonuses} /></InfoRow>}
      <InfoRow label={T('أخذ')}><Money value={-taken} /></InfoRow>
      <InfoRow label={T('المتبقي له')}>
        <Money value={remaining} />
      </InfoRow>
    </Card>
  );
}

/** Invoice paper preview; same layout the PDF print will use. */
export function InvoicePaper({ workshop, logo, number, date, customer, vehicle, items,
  totalHt, tvaServices, tvaGoods, totalTtc, paid, amountInWords }: {
  workshop: string; logo?: string | null; number: string; date: string; customer: string; vehicle?: string;
  items: { description: string; amount: number }[];
  totalHt: number; tvaServices?: number; tvaGoods?: number; totalTtc: number;
  paid?: number; amountInWords?: string;
}) {
  return (
    <div className="gm-invoice">
      <div className="gm-invoice__head">
        <span className="gm-invoice__brand">
          {logo && <img className="gm-invoice__logo" src={logo} alt="" />}
          <b>{workshop} — {T('فاتورة')} {number}</b>
        </span>
        <bdi dir="ltr">{date}</bdi>
      </div>
      <div className="gm-invoice__meta">
        {T('الزبون: {0}', customer)}{vehicle ? ` · ${vehicle}` : ''}
      </div>
      {items.map((it, i) => (
        <InfoRow key={i} label={it.description}><Money value={it.amount} /></InfoRow>
      ))}
      <InfoRow label={T('المجموع HT')}><Money value={totalHt} /></InfoRow>
      {tvaServices !== undefined && tvaServices > 0 &&
        <InfoRow label={T('TVA خدمات')}><Money value={tvaServices} /></InfoRow>}
      {tvaGoods !== undefined && tvaGoods > 0 &&
        <InfoRow label={T('TVA سلع')}><Money value={tvaGoods} /></InfoRow>}
      <InfoRow label={T('المجموع TTC')}><Money value={totalTtc} /></InfoRow>
      {paid !== undefined &&
        <InfoRow label={T('المدفوع / المتبقي')}>
          <><Money value={paid} /> / <Money value={totalTtc - paid} /></>
        </InfoRow>}
      {amountInWords &&
        <div className="gm-invoice__words">{amountInWords}</div>}
    </div>
  );
}

export { Badge };
