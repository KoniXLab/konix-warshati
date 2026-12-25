import { useCallback, useEffect, useRef, useState, type ReactNode } from 'react';
import {
  AlertBanner, Avatar, Badge, BigActionButton, Button, Card, ConfirmDialog,
  DataTable, DateField, EmptyState, FormGrid, IconButton, InfoRow, InvoicePaper, JobRow,
  InvoiceSheet, Modal, Money, NumberField, PageHeader, PhotoGallery, PhotoGrid, PhotoStrip,
  PrintPreview, RepairCard, SectionTitle, SegmentedControl, SelectAddField, SelectField,
  StatCard, StatusBadge, Tabs, TextField, THEME_PALETTES, THEME_STYLES, TimeField,
  Page, InfoChip, ToolButton, Toolbar, UI_DENSITIES, UI_INTERFACES,
  applyDensity, applyGestures, applyInterface, applyTheme,
  getDensity, getGestures, getInterface, getTheme,
  type ThemePalette, type ThemeStyle, type UiDensity, type UiInterface,
  WarningConfirmDialog, WeekStrip,
  WorkerChips, WorkerStatementCard, sha256Hex, useToast, type PickedPhoto,
  fmtFileSize, isImageFile, isPdfFile, ResolvedPhoto, usePhotoSrc,
} from '../components';
import { client, localDateStr, type Row } from '../data/client';
import { Icon } from '../components/icons';
import { T, isFr, useI18n } from '../i18n';

let lastViewError = { msg: '', at: 0 };
function useView(name: string) {
  const toast = useToast();
  const [rows, setRows] = useState<Row[]>([]);
  const [loading, setLoading] = useState(true);
  const reload = useCallback(async () => {
    setLoading(true);
    try { setRows(await client.view(name)); }
    catch (e: any) {
      setRows([]);
      // Surface the failure once instead of a silent empty screen; several
      // views failing together (DB down) must not stack identical toasts.
      const msg = String(e?.message ?? e);
      const now = Date.now();
      if (msg !== lastViewError.msg || now - lastViewError.at > 5000) {
        lastViewError = { msg, at: now };
        toast(msg, 'err');
      }
    }
    finally { setLoading(false); }
  }, [name, toast]);
  useEffect(() => { void reload(); }, [reload]);
  return { rows, loading, reload };
}

/** One-shot navigation preset (dashboard alert -> filtered module/tab).
    Timestamped so a stale preset never hijacks a later manual visit. */
const setNavPreset = (key: string, value: string) => {
  try { sessionStorage.setItem(key, JSON.stringify({ value, at: Date.now() })); }
  catch { /* storage unavailable: plain navigation still works */ }
};
const takeNavPreset = (key: string): string | null => {
  try {
    const raw = sessionStorage.getItem(key);
    if (!raw) return null;
    sessionStorage.removeItem(key);
    const { value, at } = JSON.parse(raw);
    return Date.now() - Number(at) < 10000 ? String(value) : null;
  } catch { return null; }
};

const pad2 = (n: number) => String(n).padStart(2, '0');
const fmtTime = (iso?: string) => {
  if (!iso) return '—';
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '—';
  return `\u2066${pad2(d.getDate())}/${pad2(d.getMonth() + 1)} ${pad2(d.getHours())}:${pad2(d.getMinutes())}\u2069`;
};
const STATUS_AR: Record<string, string> = {
  booked: 'محجوز', arrived: 'حضر', in_repair: 'قيد الإصلاح', waiting_part: 'تنتظر قطعة',
  ready: 'جاهزة', delivered: 'مُسلَّمة', open: 'مفتوح', urgent: 'عاجل', present: 'حاضر',
  absent: 'غائب', half_day: 'نصف يوم', paid_leave: 'إجازة مدفوعة', unpaid_leave: 'إجازة غير مدفوعة',
  rest: 'راحة', approved: 'معتمدة', draft: 'مسودة', credited: 'مصححة', cancelled: 'ملغاة',
  no_show: 'لم يحضر', postponed: 'مؤجل', completed: 'مكتمل',
  regular: 'دائم', walk_in: 'عابر',
  installed: 'رُكّبت', waiting_install: 'تنتظر التركيب', to_order: 'يجب طلبها',
};
const st = (s?: string) => T(STATUS_AR[s ?? ''] ?? s ?? '—');
/** Repair-card meta line from data the views already return
    (received_at, priority, parts_waiting_count): the wide card earns
    its size with entry time / urgency / waiting parts. */
const NEXT_STATUS: Record<string, string> = {
  arrived: 'in_repair', in_repair: 'ready',
  waiting_part: 'in_repair', ready: 'delivered',
};
const repairMeta = (w: Row): string[] => [
  ...(w.received_at ? [T('الدخول {0}', fmtTime(w.received_at))] : []),
  ...(NEXT_STATUS[w.status] ? [T('التالي: {0}', st(NEXT_STATUS[w.status]))] : []),
  ...(w.priority === 'urgent' ? [T('عاجل')] : []),
  ...(Number(w.parts_waiting_count ?? 0) > 0
    ? [T('{0} قطعة منتظرة', Number(w.parts_waiting_count))] : []),
  ...(w.customer_phone ? [String(w.customer_phone)] : []),
];
/* Default placeholder rows seeded by DB migration 023: '<زبون>' customer
   and '<سيارة>' vehicle, non-deletable. Detected by name in both
   languages (name is data; FR display goes through T()). */
const DEFAULT_CUSTOMER_NAMES = ['<زبون>', '<Client>'];
const DEFAULT_VEHICLE_NAMES = ['<سيارة>', '<Véhicule>'];
const isDefaultCustomer = (r: Row) => DEFAULT_CUSTOMER_NAMES.includes(String(r?.name ?? '').trim());
const isDefaultVehicle = (r: Row) => [r?.name, r?.make, r?.model, r?.plate]
  .some(v => DEFAULT_VEHICLE_NAMES.includes(String(v ?? '').trim()));
const displayCustomerName = (name?: string) =>
  name && DEFAULT_CUSTOMER_NAMES.includes(name.trim()) ? T('<زبون>') : (name ?? '');
const vehicleLabel = (v: Row) => isDefaultVehicle(v) ? T('<سيارة>')
  : [v.make, v.model].filter(Boolean).join(' ') + (v.plate ? ` — ${v.plate}` : '');
const defaultsFirst = (rows: Row[], isDef: (r: Row) => boolean) =>
  [...rows].sort((a, b) => Number(isDef(b)) - Number(isDef(a)));
const customerOptionLabel = (c: Row, extra = '') => isDefaultCustomer(c)
  ? `${T('<زبون>')} (${T('افتراضي')})` : `${c.name}${extra}`;

/** 'HH:MM' local clock of a timestamp, for time-input prefill. */
const fmtClock = (iso?: string) => {
  const d = new Date(iso ?? '');
  return Number.isNaN(d.getTime()) ? '' : `${pad2(d.getHours())}:${pad2(d.getMinutes())}`;
};
/** Local today; toISOString() is UTC and can be yesterday/tomorrow here. */
const todayStr = () => localDateStr();
/** Local calendar day of a timestamp, for date-range filtering. */
const localDayOf = (iso?: string) => {
  const d = new Date(iso ?? '');
  return Number.isNaN(d.getTime()) ? String(iso ?? '').slice(0, 10) : localDateStr(d);
};
/** Value for a datetime-local input, in local time. */
const toLocalInput = (iso?: string) => {
  const d = iso ? new Date(iso) : new Date();
  if (Number.isNaN(d.getTime())) return '';
  return `${localDateStr(d)}T${pad2(d.getHours())}:${pad2(d.getMinutes())}`;
};
/** Previous local month as YYYY-MM (closing the current, incomplete month
    would freeze it, so the close dialog defaults to last month). */
const prevMonthStr = () => {
  const d = new Date();
  d.setDate(1); d.setMonth(d.getMonth() - 1);
  return localDateStr(d).slice(0, 7);
};
const errMsg = (e: any) => String(e?.message ?? e);
/** Dear's rule (22 Dec 2026): prix de vente must be greater than prix d'achat. */
const saleAboveCost = (sale: number, cost: number) =>
  !(cost > 0) || sale > cost;
const PRICE_RULE_MSG = () => T('سعر البيع يجب أن يكون أكبر من سعر الشراء');

/** Silwane money-column tints: net/TTC blue, paid green, remaining pink.
    The tint classes live in components.css; wrapping the cell content
    keeps this working whether or not DataTable columns take className. */
const TintedMoney = ({ value, tone }: { value: number; tone: 'net' | 'paid' | 'rest' }) => (
  <span className={`gm-col-${tone}`}><Money value={value} /></span>
);
/** Invoice status pill: an approved invoice with nothing left is
    «مسوّاة» (green), as in the Silwane prototype. */
const InvoiceStatus = ({ r }: { r: Row }) => (
  r.status === 'approved' && Number(r.remaining ?? 0) <= 0
    ? <StatusBadge status="paid" label={T('مسوّاة')} />
    : <StatusBadge status={r.status} label={st(r.status)} />
);

/** Reference to a job card. job_id may be missing on some repair rows
    (legacy/imported work orders); the card must still open, so the popup
    also accepts the work order / appointment and resolves the job itself. */
export type JobRef = string | {
  jobId?: string | null; workOrderId?: string | null; appointmentId?: string | null;
};
export type OpenJob = (ref: JobRef) => void;
const openRepairJob = (openJob: OpenJob, w: Row) =>
  openJob({ jobId: w.job_id ?? null, workOrderId: w.id });
const openAppointmentJob = (openJob: OpenJob, a: Row) =>
  openJob({ jobId: a.job_id ?? null, appointmentId: a.id });

/** Estimated duration is entered in hours + days; the API stores minutes. */
export const durationToMinutes = (days: string, hours: string) => {
  const total = (Number(days) || 0) * 24 * 60 + (Number(hours) || 0) * 60;
  return total > 0 ? Math.round(total) : null;
};
export const fmtDuration = (minutes?: number | null) => {
  if (!minutes) return '';
  const d = Math.floor(minutes / 1440);
  const h = Math.round((minutes % 1440) / 60);
  return [d ? T('{0} يوم', d) : '', h ? T('{0} ساعة', h) : ''].filter(Boolean).join(T(' و')) || T('أقل من ساعة');
};

const workersText = (w: Row): string => Array.isArray(w?.workers)
  ? w.workers.join(', ') : String(w?.workers ?? '');
const workersOf = (w: Row) =>
  workersText(w).split(', ').filter(Boolean)
    .map((name: string, i: number) => ({ id: String(i), name }));

/** Store one picked photo and return the path kept in the database:
    the Electron relative path when available, else the preview object URL
    (browser demo only — it does not survive a reload). */
async function storePhoto(p: PickedPhoto): Promise<string> {
  if (typeof window !== 'undefined' && window.garage?.savePhoto)
    return client.savePhoto(p.file.name, await p.file.arrayBuffer());
  return p.preview;
}
/** Register picked photos as attachments of a job/appointment/customer. */
async function registerPhotos(photos: PickedPhoto[], ownerType: string, ownerId: string,
  description: string | null = null) {
  for (const p of photos) {
    if (p.file.size > 25 * 1024 * 1024)
      throw new Error(T('الملف أكبر من 25MB: {0}', p.file.name));
    const path = await storePhoto(p);
    // Original name rides in description when none given; mime/size exact.
    await client.call('register_attachment',
      [ownerType, ownerId, path, await sha256Hex(p.file),
       p.file.type || null, p.file.size, description ?? p.file.name]);
  }
}

/** Unlimited vehicle photos (1..∞): ui.vehicle_photos +
    add_vehicle_photo/delete_vehicle_photo. Demo/unknown view guards
    to an empty list instead of breaking the screen. */
function VehiclePhotos({ vehicleId }: { vehicleId?: string | null }) {
  const toast = useToast();
  const [rows, setRows] = useState<Row[]>([]);
  const [picked, setPicked] = useState<PickedPhoto[]>([]);
  const load = useCallback(async () => {
    if (!vehicleId) { setRows([]); return; }
    try {
      const all = await client.view('vehicle_photos');
      setRows(all.filter((r: Row) => r.vehicle_id === vehicleId));
    } catch { setRows([]); }
  }, [vehicleId]);
  useEffect(() => { void load(); }, [load]);
  if (!vehicleId) return null;
  const add = async () => {
    try {
      for (const ph of picked) {
        const path = await storePhoto(ph);
        await client.call('add_vehicle_photo', [vehicleId, path, null]);
      }
      setPicked([]); toast(T('أُضيفت صور السيارة'), 'ok'); await load();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const del = async (id: string) => {
    try {
      await client.call('delete_vehicle_photo', [id]);
      toast(T('حُذفت الصورة'), 'ok'); await load();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  return <div className="gm-mt">
    <SectionTitle>{T('صور السيارة')} ({rows.length})</SectionTitle>
    <PhotoGrid emptyText={T('لا صور بعد')} deleteLabel={T('حذف الصورة')}
      photos={rows.map(r => ({ id: r.id, path: r.path, caption: r.caption }))}
      onDelete={id => void del(id)} />
    <PhotoGallery label={T('إضافة صور السيارة')} photos={picked} onChange={setPicked} />
    {picked.length > 0 &&
      <Button variant="gold" icon="image" onClick={() => void add()}>
        {T('حفظ الصور')} ({picked.length})</Button>}
  </div>;
}

/* ---------------- Dashboard alerts ---------------- */
/** Three alert cards (appointments / low stock / old debts), each a
    count + top rows from api.dashboard_alerts; click opens the module
    pre-filtered, an appointment row opens its job card. */
function DashboardAlerts({ alerts, go, openJob }: {
  alerts: any; go: (s: string) => void; openJob: OpenJob;
}) {
  const appt = alerts?.appointments ?? { total: 0, overdue: 0, today: 0, rows: [] };
  const stock = alerts?.low_stock ?? { total: 0, negative: 0, rows: [] };
  const debts = alerts?.old_debts ?? { total: 0, total_remaining: 0, rows: [] };
  const goAppointments = () => { setNavPreset('gm-appt-range', 'week'); go('appointments'); };
  const goStock = () => { setNavPreset('gm-stock-low', '1'); go('stock'); };
  const goDebts = () => { setNavPreset('gm-payments-tab', 'debts'); go('payments'); };
  const card = (opts: {
    icon: string; title: string; count: number; tone: 'urgent' | 'wait' | 'ok';
    sub: string; empty: string; rows: ReactNode; onOpen: () => void;
  }) => (
    <div className="gm-card gm-alert-card">
      <button type="button" className="gm-alert-card__head" onClick={opts.onOpen}>
        <span className="gm-alert-card__icon"><Icon name={opts.icon} size={20} /></span>
        <span className="gm-alert-card__titles">
          <b>{opts.title}</b><small>{opts.sub}</small>
        </span>
        <Badge tone={opts.count > 0 ? opts.tone : 'ok'}>{opts.count}</Badge>
      </button>
      <div className="gm-alert-card__rows">
        {opts.count === 0
          ? <div className="gm-alert-card__empty">{opts.empty}</div>
          : opts.rows}
      </div>
      <button type="button" className="gm-alert-card__more" onClick={opts.onOpen}>
        {T('عرض الكل')} <Icon name="arrow-right" size={14} />
      </button>
    </div>
  );
  return <>
    <SectionTitle>{T("تنبيهات")}</SectionTitle>
    <div className="gm-alerts-grid">
      {card({
        icon: 'calendar', title: T('مواعيد قريبة'), count: Number(appt.total ?? 0),
        tone: Number(appt.overdue ?? 0) > 0 ? 'urgent' : 'wait',
        sub: T('{0} متأخر · {1} اليوم · 7 أيام قادمة', appt.overdue ?? 0, appt.today ?? 0),
        empty: T('لا مواعيد متأخرة أو قريبة'), onOpen: goAppointments,
        rows: (appt.rows ?? []).map((a: Row) => {
          const when = new Date(a.starts_at);
          const overdue = when.getTime() < Date.now();
          const isToday = localDayOf(a.starts_at) === todayStr();
          return <button key={a.id} type="button" className="gm-alert-row"
            onClick={() => openAppointmentJob(openJob, a)}>
            <span className="gm-alert-row__main">
              <b>{displayCustomerName(a.customer_name)} — {a.make} {a.model}</b>
              <small>{a.plate}{a.reason ? ` · ${a.reason}` : ''}</small>
            </span>
            <Badge tone={overdue ? 'urgent' : isToday ? 'wait' : 'info'}>
              {overdue ? T('متأخر') : isToday ? T('اليوم') : fmtTime(a.starts_at)}
              {isToday || overdue ? ` ${fmtClock(a.starts_at)}` : ''}
            </Badge>
          </button>;
        }),
      })}
      {card({
        icon: 'package', title: T('قطع منخفضة المخزون'), count: Number(stock.total ?? 0),
        tone: Number(stock.negative ?? 0) > 0 ? 'urgent' : 'wait',
        sub: T('الرصيد عند الحد الأدنى أو أقل · {0} سالبة', stock.negative ?? 0),
        empty: T('المخزون سليم'), onOpen: goStock,
        rows: (stock.rows ?? []).map((r: Row) => (
          <button key={r.id} type="button" className="gm-alert-row" onClick={goStock}>
            <span className="gm-alert-row__main">
              <b>{r.name}</b><small>{r.sku ?? '—'}</small>
            </span>
            <Badge tone={r.is_negative ? 'urgent' : 'wait'}>
              {T('الرصيد {0} / حد {1}', r.balance, r.min_stock)}
            </Badge>
          </button>)),
      })}
      {card({
        icon: 'banknote', title: T('ديون قديمة'), count: Number(debts.total ?? 0),
        tone: 'urgent',
        sub: T('أكثر من 30 يومًا · المجموع {0} دج',
          Number(debts.total_remaining ?? 0).toLocaleString('fr-DZ')),
        empty: T('لا ديون قديمة'), onOpen: goDebts,
        rows: (debts.rows ?? []).map((r: Row) => (
          <button key={r.id} type="button" className="gm-alert-row" onClick={goDebts}>
            <span className="gm-alert-row__main">
              <b>{displayCustomerName(r.customer_name)}</b>
              <small>{T('فاتورة {0}/{1} · منذ {2} يوم', r.year, r.number, r.age_days ?? '—')}</small>
            </span>
            <span className="gm-alert-row__amount"><Money value={Number(r.remaining)} /></span>
          </button>)),
      })}
    </div>
  </>;
}

/* ---------------- Dashboard ---------------- */
export function Dashboard({ go, openJob }: {
  go: (s: string) => void; openJob: OpenJob;
}) {
  const toast = useToast();
  const dash = useView('dashboard_today');
  const current = useView('current_repairs');
  const scheduled = useView('scheduled_repairs');
  // Bounded server call (migration 028): count + top 5 per group --
  // appointments overdue/today/+7d, low stock (balance <= min_stock),
  // old debts (approved, remaining > 0, issued > 30 days ago).
  const [alerts, setAlerts] = useState<any>(null);
  const loadAlerts = useCallback(async () => {
    try { setAlerts(await client.call('dashboard_alerts', [5])); }
    catch { setAlerts(null); }
  }, []);
  useEffect(() => { void loadAlerts(); }, [loadAlerts]);
  const d = dash.rows[0] ?? {};
  const startFromAppointment = async (a: Row) => {
    try {
      const r = await client.call('start_repair',
        [a.customer_id, a.vehicle_id, [], a.id, a.priority ?? 'normal', null, null]);
      toast(T('بدأ الإصلاح، أمر {0}/{1} — بطاقة المهمة نفسها', r.year, r.number), 'ok');
      await Promise.all([current.reload(), scheduled.reload()]);
      openJob({ jobId: r.job_id ?? a.job_id ?? null, workOrderId: r.id ?? null, appointmentId: a.id });
    } catch (e: any) { toast(String(e?.message ?? e), 'err'); }
  };
  return <Page buttons={[
      { color: '#3B82F6', title: T('موعد جديد'), icon: 'calendar', callback: () => go('appointments') },
      { color: '#F59E0B', title: T('بدء إصلاح'), icon: 'wrench', hot: true, callback: () => go('repairs') },
      { color: '#0EA5E9', title: T('تحديث'), icon: 'refresh',
        callback: () => { void dash.reload(); void current.reload(); void scheduled.reload(); void loadAlerts(); } },
    ]}
    info={<>
      <InfoChip>Σ {T('نقدي اليوم')}: <Money value={Number(d.cash_in_today ?? 0) - Number(d.cash_out_today ?? 0)} /></InfoChip>
      <InfoChip>{T('ديون لدى الزبائن')}: <Money value={Number(d.customer_debt ?? 0)} /></InfoChip>
    </>}
    infoRight={<InfoChip>{T('{0} حاضر · {1} غائب', d.workers_present ?? 0, d.workers_absent ?? 0)}</InfoChip>}>
    <div className="gm-big-grid">
      <BigActionButton icon="calendar" title={T("إنشاء موعد")} subtitle={T("زبون وسيارة وتاريخ وأولوية")} color="blue" onClick={() => go('appointments')} />
      <BigActionButton icon="wrench" title={T("بداية إصلاح سيارة")} subtitle={T("مع اختيار العمال الذين يصلحونها")} color="gold" onClick={() => go('repairs')} />
      <BigActionButton icon="activity" title={T("الإصلاحات الحالية")} subtitle={T('{0} قيد الإصلاح · {1} تنتظر قطعة', d.repairs_in_progress ?? 0, d.waiting_for_part ?? 0)} color="green" onClick={() => go('repairs')} />
    </div>
    <DashboardAlerts alerts={alerts} go={go} openJob={openJob} />
    <SectionTitle>{T("الإصلاحات الحالية")}</SectionTitle>
    <div className="gm-grid">
      {current.rows.map(w => (
        <RepairCard key={w.id} title={`${w.make} ${w.model} — ${w.customer_name}`}
          status={w.status} statusLabel={st(w.status)}
          detail={`${w.plate} · ${T('أمر {0}/{1}', w.year, w.number)}`}
          meta={repairMeta(w)}
          workers={workersOf(w)} remaining={Number(w.total_ht)}
          onOpen={() => openRepairJob(openJob, w)} />
      ))}
      {current.rows.length === 0 && <Card><EmptyState text={T("لا إصلاحات حالية")} /></Card>}
    </div>
    <SectionTitle>{T("المبرمجة اليوم والتالية")}</SectionTitle>
    <div className="gm-stack">
      {scheduled.rows.map(a => (
        <JobRow key={a.id} time={fmtTime(a.starts_at)}
          onOpen={() => openAppointmentJob(openJob, a)}
          title={`${a.customer_name} — ${a.make} ${a.model}`}
          detail={`${a.reason ?? ''}${a.duration_minutes ? ` · ${fmtDuration(a.duration_minutes)}` : ''}${a.postponements ? ` · ${T('أُجّل {0} مرة', a.postponements)}` : ''}`}
          status={a.priority === 'urgent' ? 'urgent' : a.status}
          statusLabel={a.priority === 'urgent' ? T('عاجل') : st(a.status)}
          actions={<>
            <Button size="sm" variant="primary" onClick={() => openAppointmentJob(openJob, a)} icon="clipboard">{T("بطاقة المهمة")}</Button>
            <Button size="sm" variant="gold" onClick={() => void startFromAppointment(a)} icon="play">
              {T("بداية الإصلاح")}</Button>
          </>} />
      ))}
      {scheduled.rows.length === 0 && <Card><EmptyState text={T("لا مواعيد مبرمجة")} /></Card>}
    </div>
    <SectionTitle>{T("أرقام سريعة")}</SectionTitle>
    <div className="gm-grid">
      <StatCard title={T("نقدي اليوم")} value={Number(d.cash_in_today ?? 0) - Number(d.cash_out_today ?? 0)} currency={T("دج")}
        sub={T('محصّل {0} · مدفوع {1}', Number(d.cash_in_today ?? 0).toLocaleString('fr-DZ'), Number(d.cash_out_today ?? 0).toLocaleString('fr-DZ'))} />
      <StatCard title={T("ديون لدى الزبائن")} value={Number(d.customer_debt ?? 0)} currency={T("دج")} />
      <StatCard title={T("حضور العمال اليوم")} value={T('{0} حاضر · {1} غائب', d.workers_present ?? 0, d.workers_absent ?? 0)} />
      <StatCard title={T("تنبيهات")} value={Number(d.alerts_count ?? 0)} />
    </div>
  </Page>;
}

/* ---------------- shared pickers ---------------- */
/** Add-customer mini-form, opened by the + beside the customer select. */
export function AddCustomerModal({ onClose, onCreated }: {
  onClose: () => void; onCreated: (id: string) => void;
}) {
  const toast = useToast();
  const [form, setForm] = useState({ name: '', phone: '', email: '', type: 'walk_in' });
  const [photo, setPhoto] = useState<PickedPhoto[]>([]);
  const save = async () => {
    if (!form.name.trim()) { toast(T('اسم الزبون مطلوب'), 'err'); return; }
    try {
      const photoPath = photo.length ? await storePhoto(photo[0]) : null;
      const id = await client.call('upsert_customer',
        [null, form.name.trim(), form.phone.trim() || null, null, null,
         form.type, form.email.trim() || null, photoPath]);
      if (photo.length)
        await client.call('register_attachment',
          ['customer', id, photoPath, await sha256Hex(photo[0].file),
           photo[0].file.type || null, photo[0].file.size, null]);
      setForm({ name: '', phone: '', email: '', type: 'walk_in' }); setPhoto([]);
      toast(T('أُضيف الزبون'), 'ok'); onCreated(id);
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  return (
    <Modal title={T("زبون جديد")} subtitle={T("الدائم ملفه كامل، والعابر يكفيه الاسم")} onClose={onClose}
      actions={<><Button onClick={onClose} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => void save()} icon="check">{T("حفظ")}</Button></>}>
      <FormGrid>
        <TextField label={T("الاسم")} value={form.name}
          onChange={e => setForm({ ...form, name: e.target.value })} />
        <SelectField label={T("النوع")} value={form.type}
          onChange={e => setForm({ ...form, type: e.target.value })}
          options={[{ value: 'regular', label: T('دائم') }, { value: 'walk_in', label: T('عابر') }]} />
        <TextField label={T("الهاتف")} value={form.phone}
          onChange={e => setForm({ ...form, phone: e.target.value })} />
        <TextField label="Email" type="email" value={form.email}
          onChange={e => setForm({ ...form, email: e.target.value })} />
      </FormGrid>
      <PhotoGallery label={T("صورة الزبون")} photos={photo}
        onChange={p => setPhoto(p.slice(-1))} />
    </Modal>
  );
}

/** Add-vehicle mini-form: VIN, year, color, matricule. */
export function AddVehicleModal({ customerId, customers, onClose, onCreated }: {
  customerId: string; customers?: Row[]; onClose: () => void; onCreated: (id: string) => void;
}) {
  const toast = useToast();
  const [owner, setOwner] = useState(customerId);
  const [form, setForm] = useState({ make: '', model: '', plate: '', year: '', vin: '', color: '' });
  const save = async () => {
    if (!owner) { toast(T('اختر الزبون أولًا'), 'err'); return; }
    if (!form.plate.trim()) { toast(T('matricule مطلوب'), 'err'); return; }
    const year = form.year.trim() ? Number(form.year) : null;
    if (year !== null && (!Number.isInteger(year) || year < 1950 || year > 2100)) {
      toast(T('سنة السيارة يجب أن تكون بين 1950 و2100'), 'err'); return;
    }
    try {
      const id = await client.call('upsert_vehicle',
        [null, owner, form.make.trim(), form.model.trim(), form.plate.trim(),
         year, form.vin.trim() || null, null, form.color.trim() || null]);
      setForm({ make: '', model: '', plate: '', year: '', vin: '', color: '' });
      toast(T('أُضيفت السيارة'), 'ok'); onCreated(id);
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  return (
    <Modal title={T("سيارة جديدة")} onClose={onClose}
      actions={<><Button onClick={onClose} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => void save()} icon="check">{T("حفظ")}</Button></>}>
      <FormGrid>
        {customers && <SelectField label={T("الزبون")} value={owner}
          onChange={e => setOwner(e.target.value)}
          options={customers.map(c => ({ value: c.id, label: displayCustomerName(c.name) }))} />}
        <TextField label={T("الصنع")} value={form.make}
          onChange={e => setForm({ ...form, make: e.target.value })} />
        <TextField label={T("الموديل")} value={form.model}
          onChange={e => setForm({ ...form, model: e.target.value })} />
        <TextField label="Matricule" value={form.plate}
          onChange={e => setForm({ ...form, plate: e.target.value })} />
        <NumberField label={T("السنة")} value={form.year}
          onChange={e => setForm({ ...form, year: e.target.value })} />
        <TextField label="VIN" value={form.vin}
          onChange={e => setForm({ ...form, vin: e.target.value })} />
        <TextField label={T("اللون")} value={form.color}
          onChange={e => setForm({ ...form, color: e.target.value })} />
      </FormGrid>
    </Modal>
  );
}

/* ---------------- Appointments ---------------- */
export function Appointments({ openJob }: { openJob: OpenJob }) {
  const toast = useToast();
  const all = useView('appointments_all');
  const customers = useView('customer_balances');
  const vehicles = useView('vehicles');
  const [open, setOpen] = useState(false);
  const [addCustomer, setAddCustomer] = useState(false);
  const [addVehicle, setAddVehicle] = useState(false);
  const [from, setFrom] = useState('');
  const [to, setTo] = useState(() => {
    if (takeNavPreset('gm-appt-range') !== 'week') return '';
    const d = new Date(); d.setDate(d.getDate() + 7);
    return localDateStr(d);
  });
  const [photos, setPhotos] = useState<PickedPhoto[]>([]);
  const [form, setForm] = useState({ customer: '', vehicle: '', when: '',
    days: '', hours: '', reason: '', priority: 'normal' });
  const rows = all.rows.filter(a => {
    const day = localDayOf(a.starts_at);
    return (!from || day >= from) && (!to || day <= to);
  });
  const [postponeFor, setPostponeFor] = useState<Row | null>(null);
  const [overlapWarn, setOverlapWarn] = useState<string | null>(null);
  const [postponeWhen, setPostponeWhen] = useState('');
  const customerVehicles = vehicles.rows.filter(v => v.customer_id === form.customer);
  const save = async (confirmOverlap = false) => {
    if (!form.customer || !form.vehicle) { toast(T('اختر الزبون والسيارة من القاعدة'), 'err'); return; }
    if (!form.when) { toast(T('حدد تاريخ الموعد ووقته'), 'err'); return; }
    const when = new Date(form.when);
    if (Number.isNaN(when.getTime())) { toast(T('حدد تاريخ الموعد ووقته'), 'err'); return; }
    try {
      const r = await client.call('create_appointment',
        [form.customer, form.vehicle, when.toISOString(),
         durationToMinutes(form.days, form.hours), form.reason.trim(), form.priority, confirmOverlap]);
      if (photos.length) await registerPhotos(photos, r.job_id ? 'job' : 'appointment', r.job_id ?? r.id);
      setOpen(false); setPhotos([]);
      setForm({ customer: '', vehicle: '', when: '', days: '', hours: '', reason: '', priority: 'normal' });
      toast(T('أُنشئ الموعد وفُتحت بطاقة المهمة'), 'ok');
      await all.reload();
      openJob({ jobId: r.job_id ?? null, appointmentId: r.id ?? null });
    } catch (e: any) {
      const msg = String(e?.message ?? e);
      if (msg.includes('GM_APPOINTMENT_OVERLAP') && !confirmOverlap) {
        setOverlapWarn(msg);
      } else toast(msg, 'err');
    }
  };
  const postpone = async () => {
    if (!postponeFor) return;
    const when = new Date(postponeWhen);
    if (!postponeWhen || Number.isNaN(when.getTime())) {
      toast(T('حدد تاريخ الموعد ووقته'), 'err'); return;
    }
    try {
      await client.call('postpone_appointment',
        [postponeFor.id, when.toISOString(), null, 'customer']);
      setPostponeFor(null); setPostponeWhen('');
      toast(T('أُجّل الموعد وسُجّل في سجله'), 'ok'); await all.reload();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const startRepair = async (a: Row) => {
    try {
      const r = await client.call('start_repair',
        [a.customer_id, a.vehicle_id, [], a.id, a.priority ?? 'normal', null, null]);
      toast(T('بدأ الإصلاح، أمر {0}/{1}', r.year, r.number), 'ok');
      await all.reload();
      openJob({ jobId: r.job_id ?? a.job_id ?? null, workOrderId: r.id ?? null, appointmentId: a.id });
    } catch (e: any) { toast(String(e?.message ?? e), 'err'); }
  };
  const days = Array.from({ length: 7 }, (_, i) => {
    const d = new Date(); d.setDate(d.getDate() - ((d.getDay() + 1) % 7) + i);
    return { label: [T('الأحد'), T('الاثنين'), T('الثلاثاء'), T('الأربعاء'), T('الخميس'), T('الجمعة'), T('السبت')][d.getDay()],
             day: d.getDate(), today: d.toDateString() === new Date().toDateString() };
  });
  const openNew = () => {
    const dc = customers.rows.find(isDefaultCustomer);
    const dv = dc && vehicles.rows.find(v => v.customer_id === dc.id && isDefaultVehicle(v));
    setForm(f => ({ ...f, customer: dc?.id ?? '', vehicle: dv?.id ?? '' }));
    setOpen(true);
  };
  const todayCount = all.rows.filter(a => localDayOf(a.starts_at) === todayStr()).length;
  return <Page buttons={[
      { color: '#3B82F6', title: T('موعد جديد'), icon: 'calendar', callback: openNew },
      { color: '#F59E0B', title: T('اليوم'), icon: 'clock', hot: true,
        callback: () => { setFrom(todayStr()); setTo(todayStr()); } },
      { color: '#0EA5E9', title: T('تحديث'), icon: 'refresh', callback: () => void all.reload() },
    ]}
    info={<InfoChip>{T('مواعيد اليوم')}: {todayCount}</InfoChip>}
    infoRight={<InfoChip>{T('المعروضة')}: {rows.length} / {all.rows.length}</InfoChip>}>
    <WeekStrip days={days} />
    <div className="gm-filterbar gm-mt">
      <DateField label={T("من تاريخ")} value={from} onChange={e => setFrom(e.target.value)} />
      <DateField label={T("إلى تاريخ")} value={to} onChange={e => setTo(e.target.value)} />
      {(from || to) && <Button onClick={() => { setFrom(''); setTo(''); }}>{T("إلغاء الفلترة")}</Button>}
      <span className="gm-muted">{rows.length} {T("موعد")}</span>
    </div>
    <div className="gm-stack">
      {rows.map(a => (
        <JobRow key={a.id} time={fmtTime(a.starts_at)}
          onOpen={() => openAppointmentJob(openJob, a)}
          title={`${a.customer_name} — ${a.make} ${a.model} ${a.plate ?? ''}`}
          detail={`${a.reason ?? ''}${a.duration_minutes ? ` · ${T('مدة تقديرية {0}', fmtDuration(a.duration_minutes))}` : ''}${a.postponements ? ` · ${T('أُجّل {0} مرة', a.postponements)}` : ''}`}
          status={a.priority === 'urgent' ? 'urgent' : a.status}
          statusLabel={a.priority === 'urgent' ? T('عاجل') : st(a.status)}
          actions={<>
            <Button size="sm" variant="primary" onClick={() => openAppointmentJob(openJob, a)} icon="clipboard">{T("بطاقة المهمة")}</Button>
            {['booked', 'arrived'].includes(a.status) && <>
              <Button size="sm" onClick={() => {
                setPostponeFor(a); setPostponeWhen(toLocalInput(a.starts_at));
              }} icon="clock">{T("تأجيل")}</Button>
              <Button size="sm" variant="gold" onClick={() => void startRepair(a)} icon="play">{T("بداية الإصلاح")}</Button>
            </>}
          </>} />
      ))}
      {rows.length === 0 && <Card><EmptyState text={T("لا مواعيد في هذه الفترة")} /></Card>}
    </div>
    {open && <Modal title={T("إنشاء موعد")} subtitle={T("الزبون والسيارة من القاعدة · المدة بالساعات والأيام واختيارية")}
      onClose={() => setOpen(false)} wide
      actions={<><Button onClick={() => setOpen(false)} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => void save()}>{T("حفظ وفتح بطاقة المهمة")}</Button></>}>
      <FormGrid>
        <SelectAddField label={T("الزبون")} value={form.customer} addLabel={T("إضافة زبون جديد")}
          onAdd={() => setAddCustomer(true)}
          onChange={e => setForm({ ...form, customer: e.target.value, vehicle: '' })}
          options={[{ value: '', label: T('— اختر الزبون —') },
            ...defaultsFirst(customers.rows, isDefaultCustomer).map(c => ({ value: c.id,
              label: customerOptionLabel(c, ` (${st(c.customer_type ?? 'walk_in')})${c.phone ? ` · ${c.phone}` : ''}`) }))]} />
        <SelectAddField label={T("السيارة")} value={form.vehicle} addLabel={T("إضافة سيارة جديدة")}
          onAdd={() => setAddVehicle(true)}
          onChange={e => setForm({ ...form, vehicle: e.target.value })}
          options={[{ value: '', label: form.customer ? T('— اختر السيارة —') : T('— اختر الزبون أولًا —') },
            ...defaultsFirst(customerVehicles, isDefaultVehicle).map(v => ({ value: v.id,
              label: isDefaultVehicle(v) ? `${T('<سيارة>')} (${T('افتراضي')})`
                : `${v.make} ${v.model} — ${v.plate}${v.color ? ` · ${v.color}` : ''}` }))]} />
        <TextField label={T("التاريخ والوقت")} type="datetime-local" value={form.when}
          onChange={e => setForm({ ...form, when: e.target.value })} />
        <SelectField label={T("الأولوية")} value={form.priority}
          onChange={e => setForm({ ...form, priority: e.target.value })}
          options={[{ value: 'normal', label: T('عادي') }, { value: 'urgent', label: T('عاجل') }]} />
        <NumberField label={T("المدة التقديرية (أيام)")} placeholder={T("اختيارية")} min="0"
          value={form.days} onChange={e => setForm({ ...form, days: e.target.value })} />
        <NumberField label={T("المدة التقديرية (ساعات)")} placeholder={T("اختيارية")} min="0"
          value={form.hours} onChange={e => setForm({ ...form, hours: e.target.value })} />
        <TextField label={T("سبب الزيارة")} value={form.reason}
          onChange={e => setForm({ ...form, reason: e.target.value })} />
      </FormGrid>
      <PhotoGallery label={T("صور السيارة / العطل")} photos={photos} onChange={setPhotos} />
    </Modal>}
    {overlapWarn && <WarningConfirmDialog title={T("تحذير: تداخل مواعيد")}
      detail={overlapWarn} confirmLabel={T("متابعة رغم التداخل")} cancelLabel={T("إلغاء")}
      onConfirm={() => { setOverlapWarn(null); void save(true); }}
      onCancel={() => setOverlapWarn(null)} />}
    {postponeFor && <Modal title={T("تأجيل الموعد")}
      subtitle={`${postponeFor.customer_name} — ${postponeFor.make} ${postponeFor.model}`}
      onClose={() => setPostponeFor(null)}
      actions={<><Button onClick={() => setPostponeFor(null)} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => void postpone()} icon="check">{T("حفظ التأجيل")}</Button></>}>
      <FormGrid>
        <TextField label={T("التاريخ والوقت الجديد")} type="datetime-local"
          value={postponeWhen} onChange={e => setPostponeWhen(e.target.value)} />
      </FormGrid>
    </Modal>}
    {addCustomer && <AddCustomerModal onClose={() => setAddCustomer(false)}
      onCreated={async id => {
        setAddCustomer(false); await customers.reload();
        setForm(f => ({ ...f, customer: id, vehicle: '' }));
      }} />}
    {addVehicle && <AddVehicleModal customerId={form.customer}
      onClose={() => setAddVehicle(false)}
      onCreated={async id => {
        setAddVehicle(false); await vehicles.reload();
        setForm(f => ({ ...f, vehicle: id }));
      }} />}
  </Page>;
}

/* ---------------- Repair window: parts + service pricing ---------------- */
/** Add-mode for a part/service line: catalog, new-saved-to-catalog, name-only. */
type LineMode = 'catalog' | 'new' | 'free';
const modeOptions = (): { value: LineMode; label: string }[] => [
  { value: 'catalog', label: T('من قاعدة البيانات') },
  { value: 'new', label: T('جديد يُحفظ') },
  { value: 'free', label: T('اسم فقط') },
];
const sourceBadge = (catalogId: unknown) => catalogId
  ? <Badge tone="info">{T("كتالوج")}</Badge> : <Badge tone="gold">{T("حر")}</Badge>;

/** Edit one part line: name, qty, sale price, cost, install status. */
export function EditPartDialog({ part, onClose, onSaved }: {
  part: Row; onClose: () => void; onSaved: () => void;
}) {
  const toast = useToast();
  const [form, setForm] = useState({
    description: String(part.description ?? part.name ?? ''),
    qty: String(part.quantity), price: String(part.unit_price),
    cost: String(part.unit_cost ?? 0), status: String(part.install_status),
  });
  const [warn, setWarn] = useState<string | null>(null);
  const save = async (confirm = false) => {
    if (!form.description.trim()) { toast(T('اسم القطعة مطلوب'), 'err'); return; }
    if (!(Number(form.qty) > 0)) { toast(T('الكمية يجب أن تكون أكبر من صفر'), 'err'); return; }
    if (form.price.trim() === '' || !(Number(form.price) >= 0)) {
      toast(T('ثمن البيع مطلوب ولا يكون سالبًا'), 'err'); return;
    }
    if (form.cost.trim() !== '' && !(Number(form.cost) >= 0)) {
      toast(T('التكلفة لا تكون سالبة'), 'err'); return;
    }
    if (!saleAboveCost(Number(form.price), Number(form.cost) || 0)) {
      toast(PRICE_RULE_MSG(), 'err'); return;
    }
    try {
      await client.call('update_work_order_product',
        [part.id, form.description.trim(), Number(form.qty),
         Number(form.price), form.cost.trim() === '' ? null : Number(form.cost),
         form.status, confirm]);
      setWarn(null); toast(T('حُدّثت القطعة'), 'ok'); onSaved(); onClose();
    } catch (e: any) {
      const msg = String(e?.message ?? e);
      if (msg.includes('GM_STOCK_NEGATIVE') && !confirm) setWarn(msg);
      else toast(msg, 'err');
    }
  };
  return <>
    <Modal title={T("تعديل قطعة")} subtitle={part.product_id ? T('قطعة من الكتالوج') : T('سطر حر — اسم فقط')}
      onClose={onClose}
      actions={<><Button onClick={onClose} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => void save()} icon="check">{T("حفظ التعديل")}</Button></>}>
      <FormGrid>
        <TextField label={T("الاسم")} value={form.description}
          onChange={e => setForm({ ...form, description: e.target.value })} />
        <NumberField label={T("الكمية")} value={form.qty}
          onChange={e => setForm({ ...form, qty: e.target.value })} />
        <NumberField label={T("ثمن البيع للزبون HT")} value={form.price}
          onChange={e => setForm({ ...form, price: e.target.value })} />
        <NumberField label={T("التكلفة")} value={form.cost}
          onChange={e => setForm({ ...form, cost: e.target.value })} />
        <SelectField label={T("الحالة")} value={form.status}
          onChange={e => setForm({ ...form, status: e.target.value })}
options={[
            { value: 'to_order', label: T('يجب طلبها') },
            { value: 'waiting_install', label: T('تنتظر التركيب') },
            { value: 'installed', label: T('رُكّبت') }]} />
      </FormGrid>
    </Modal>
    {warn && <WarningConfirmDialog title={T("تحذير: مخزون سالب")} detail={warn}
      confirmLabel={T("المتابعة رغم السالب")} cancelLabel={T("إلغاء")}
      onConfirm={() => void save(true)} onCancel={() => setWarn(null)} />}
  </>;
}

/** Edit one service line: name, qty, customer price, worker, fee. */
export function EditServiceDialog({ service, workers, onClose, onSaved }: {
  service: Row; workers: Row[]; onClose: () => void; onSaved: () => void;
}) {
  const toast = useToast();
  const [form, setForm] = useState({
    description: String(service.description ?? ''),
    qty: String(service.quantity), price: String(service.customer_price),
    worker: String(service.worker_id ?? ''), fee: String(service.worker_fee ?? ''),
  });
  const save = async () => {
    if (!form.description.trim()) { toast(T('اسم الخدمة مطلوب'), 'err'); return; }
    if (!(Number(form.qty) > 0)) { toast(T('الكمية يجب أن تكون أكبر من صفر'), 'err'); return; }
    if (form.price.trim() === '' || !(Number(form.price) >= 0)) {
      toast(T('سعر الخدمة مطلوب ولا يكون سالبًا'), 'err'); return;
    }
    if (form.fee.trim() !== '' && !(Number(form.fee) >= 0)) {
      toast(T('أجرة العامل لا تكون سالبة'), 'err'); return;
    }
    try {
      await client.call('update_work_order_service',
        [service.id, form.description.trim(), Number(form.qty),
         Number(form.price), form.worker || null,
         form.fee.trim() ? Number(form.fee) : null]);
      toast(T('حُدّثت الخدمة'), 'ok'); onSaved(); onClose();
    } catch (e: any) { toast(String(e?.message ?? e), 'err'); }
  };
  return (
    <Modal title={T("تعديل خدمة")} subtitle={service.service_id ? T('خدمة من الكتالوج') : T('سطر حر — اسم فقط')}
      onClose={onClose}
      actions={<><Button onClick={onClose} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => void save()} icon="check">{T("حفظ التعديل")}</Button></>}>
      <FormGrid>
        <TextField label={T("الاسم")} value={form.description}
          onChange={e => setForm({ ...form, description: e.target.value })} />
        <NumberField label={T("الكمية")} value={form.qty}
          onChange={e => setForm({ ...form, qty: e.target.value })} />
        <NumberField label={T("سعرها للزبون HT")} value={form.price}
          onChange={e => setForm({ ...form, price: e.target.value })} />
        <SelectField label={T("العامل المنفذ")} value={form.worker}
          onChange={e => setForm({ ...form, worker: e.target.value })}
          options={[{ value: '', label: T('— بلا عامل —') },
            ...workers.map(w => ({ value: w.id, label: w.name }))]} />
        <NumberField label={T("أجرة العامل")} value={form.fee}
          onChange={e => setForm({ ...form, fee: e.target.value })} />
      </FormGrid>
    </Modal>
  );
}


/** نموذج إضافة قطعة — مستخرج من نافذة الإصلاح ويُستعمل فيها وفي بطاقة المهمة.
    status: installed (تُركَّب وتُخصم من المخزون) أو to_order (تُطلب لاحقًا). */
export function AddPartForm({ workOrderId, status, onAdded }: {
  workOrderId: string; status: 'installed' | 'to_order'; onAdded: () => void;
}) {
  const toast = useToast();
  const stock = useView('stock');
  const [mode, setMode] = useState<LineMode>('catalog');
  const emptyPart = { product: '', name: '', sku: '', qty: '1', price: '', cost: '' };
  const [f, setF] = useState(emptyPart);
  const [warn, setWarn] = useState<{ msg: string; retry: () => Promise<void> } | null>(null);
  // A 'new' catalog entry created before a negative-stock warning is reused
  // on the confirm retry instead of duplicated.
  const createdProductRef = useRef<{ key: string; id: string } | null>(null);
  const addPart = (confirm = false): Promise<void> => {
    if (mode === 'catalog' && !f.product) { toast(T('اختر القطعة من قاعدة البيانات'), 'err'); return Promise.resolve(); }
    if (mode !== 'catalog' && !f.name.trim()) { toast(T('اسم القطعة مطلوب'), 'err'); return Promise.resolve(); }
    if (!(Number(f.qty) > 0)) { toast(T('الكمية يجب أن تكون أكبر من صفر'), 'err'); return Promise.resolve(); }
    if (f.price.trim() === '' || !(Number(f.price) >= 0)) {
      toast(T('ثمن البيع مطلوب ولا يكون سالبًا'), 'err'); return Promise.resolve();
    }
    if (mode === 'new' && (f.cost.trim() === '' || !(Number(f.cost) >= 0))) {
      toast(T('سعر الشراء مطلوب ولا يكون سالبًا'), 'err'); return Promise.resolve();
    }
    if (mode === 'free' && f.cost.trim() !== '' && !(Number(f.cost) >= 0)) {
      toast(T('التكلفة لا تكون سالبة'), 'err'); return Promise.resolve();
    }
    const knownCost = mode === 'catalog'
      ? Number(stock.rows.find(r => r.id === f.product)?.unit_cost ?? 0)
      : Number(f.cost) || 0;
    if (!saleAboveCost(Number(f.price), knownCost)) {
      toast(PRICE_RULE_MSG(), 'err'); return Promise.resolve();
    }
    const doAdd = async (c: boolean) => {
      let productId: string | null = mode === 'catalog' ? f.product : null;
      if (mode === 'new') {
        const key = [status, f.name.trim(), f.sku.trim(), f.cost, f.price].join('|');
        if (createdProductRef.current?.key === key) {
          productId = createdProductRef.current.id;
        } else {
          productId = await client.call('upsert_product',
            [null, f.name.trim(), f.sku.trim() || null, Number(f.cost), Number(f.price), 0]);
          createdProductRef.current = { key, id: productId as string };
        }
      }
      await client.call('add_work_order_product',
        [workOrderId, productId, Number(f.qty), Number(f.price), c, status,
         mode === 'free' ? f.name.trim() : null,
         mode === 'free' && f.cost.trim() ? Number(f.cost) : null]);
      createdProductRef.current = null;
      setF(emptyPart);
    };
    return (async () => {
      try {
        if (confirm) { await doAdd(true); setWarn(null); }
        else {
          try { await doAdd(false); }
          catch (e: any) {
            const msg = errMsg(e);
            if (msg.includes('GM_STOCK_NEGATIVE')) {
              setWarn({ msg, retry: () => addPart(true) }); return;
            }
            throw e;
          }
        }
        toast(status === 'installed' ? T('رُكّبت القطعة') : T('سُجّلت قطعة يجب طلبها'), 'ok');
        onAdded(); await stock.reload();
      } catch (e: any) { toast(errMsg(e), 'err'); }
    })();
  };
  const productOptions = [{ value: '', label: T('— اختر القطعة —') },
    ...stock.rows.map(r => ({ value: r.id, label: T('{0} (الرصيد {1})', r.name, r.balance) }))];
  return <>
    <div className="gm-actions gm-mb">
      <SegmentedControl options={modeOptions()} value={mode} onChange={setMode} />
    </div>
    <FormGrid>
      {mode === 'catalog' ? (
        <SelectAddField label={T("القطعة")} value={f.product} options={productOptions}
          addLabel={T("إضافة قطعة جديدة")} onAdd={() => setMode('new')}
          onChange={e => {
            const prod = stock.rows.find(r => r.id === e.target.value);
            setF({ ...f, product: e.target.value,
              price: prod ? String(prod.sale_price) : f.price });
          }} />
      ) : <>
        <TextField label={mode === 'new' ? T('اسم القطعة الجديدة') : T('الاسم فقط')}
          value={f.name} onChange={e => setF({ ...f, name: e.target.value })} />
        {mode === 'new' &&
          <TextField label={T("SKU (اختياري)")} value={f.sku}
            onChange={e => setF({ ...f, sku: e.target.value })} />}
      </>}
      <NumberField label={T("الكمية")} value={f.qty}
        onChange={e => setF({ ...f, qty: e.target.value })} />
      <NumberField label={T("ثمن البيع للزبون HT")} value={f.price}
        onChange={e => setF({ ...f, price: e.target.value })} />
      {mode !== 'catalog' &&
        <NumberField label={mode === 'new' ? T('سعر الشراء') : T('التكلفة (اختيارية)')}
          value={f.cost} onChange={e => setF({ ...f, cost: e.target.value })} />}
    </FormGrid>
    <Button variant="gold" onClick={() => void addPart()} icon="plus">
      {status === 'installed' ? T('تركيب قطعة') : T('قطعة يجب طلبها')}</Button>
    {warn && <WarningConfirmDialog title={T("تحذير: مخزون سالب")} detail={warn.msg}
      confirmLabel={T("المتابعة رغم السالب")} cancelLabel={T("إلغاء")}
      onConfirm={() => void warn.retry()} onCancel={() => setWarn(null)} />}
  </>;
}

/** نافذة إضافة قطعة: مركبة الآن أو يجب طلبها. */
export function AddPartDialog({ workOrderId, onClose, onAdded }: {
  workOrderId: string; onClose: () => void; onAdded: () => void;
}) {
  const [status, setStatus] = useState<'installed' | 'to_order'>('installed');
  return (
    <Modal title={T("إضافة قطعة")} onClose={onClose} wide
      actions={<Button onClick={onClose} icon="x">{T("إغلاق")}</Button>}>
      <div className="gm-actions gm-mb">
        <SegmentedControl value={status} onChange={setStatus} options={[
          { value: 'installed', label: T('قطعة مركبة') },
          { value: 'to_order', label: T('قطعة يجب طلبها') }]} />
      </div>
      <AddPartForm key={status} workOrderId={workOrderId} status={status} onAdded={onAdded} />
    </Modal>
  );
}

/** نموذج إضافة خدمة — مستخرج من نافذة الإصلاح ويُستعمل فيها وفي بطاقة المهمة. */
export function AddServiceForm({ workOrderId, onAdded }: {
  workOrderId: string; onAdded: () => void;
}) {
  const toast = useToast();
  const catalogServices = useView('services');
  const workers = useView('worker_today');
  const [serviceMode, setServiceMode] = useState<'catalog' | 'new'>('catalog');
  const [service, setService] = useState(
    { catalog: '', description: '', qty: '1', price: '', worker: '', fee: '' });
  const createdServiceRef = useRef<{ key: string; id: string } | null>(null);
  const serviceName = (r?: Row) => (r ? ((isFr() && r.name_fr) ? r.name_fr : r.name_ar) : undefined);
  const addService = async () => {
    if (!service.description.trim() || service.price.trim() === '') {
      toast(T('وصف الخدمة وسعرها للزبون مطلوبان'), 'err'); return;
    }
    if (!(Number(service.qty) > 0)) { toast(T('الكمية يجب أن تكون أكبر من صفر'), 'err'); return; }
    if (!(Number(service.price) >= 0)) { toast(T('سعر الخدمة مطلوب ولا يكون سالبًا'), 'err'); return; }
    if (service.fee.trim() !== '' && !(Number(service.fee) >= 0)) {
      toast(T('أجرة العامل لا تكون سالبة'), 'err'); return;
    }
    if (serviceMode === 'catalog' && !service.catalog) {
      toast(T('اختر الخدمة من قاعدة البيانات أو أنشئ خدمة جديدة تُحفظ فيها'), 'err'); return;
    }
    try {
      // Every service is registered in the services catalog (no free-name
      // bypass): catalog pick updates its price, new name creates the row.
      const picked = catalogServices.rows.find(r => r.id === service.catalog);
      const key = [serviceMode, service.catalog, service.description.trim(),
        service.price].join('|');
      let serviceId: string;
      if (createdServiceRef.current?.key === key) {
        serviceId = createdServiceRef.current.id;
      } else {
        serviceId = await client.call('upsert_service',
          [serviceMode === 'catalog' ? service.catalog : null,
           service.description.trim(), picked?.name_fr ?? null,
           Number(service.price)]);
        createdServiceRef.current = { key, id: serviceId as string };
      }
      await client.call('add_work_order_service',
        [workOrderId, serviceId, service.description.trim(), Number(service.qty),
         Number(service.price), service.worker || null,
         service.fee.trim() ? Number(service.fee) : null]);
      createdServiceRef.current = null;
      setService({ catalog: '', description: '', qty: '1', price: '', worker: '', fee: '' });
      toast(T('أُضيفت الخدمة بسعرها'), 'ok'); onAdded();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  return <>
    <div className="gm-actions gm-mb">
      <SegmentedControl options={modeOptions().filter(o => o.value !== 'free')}
        value={serviceMode} onChange={v => setServiceMode(v as 'catalog' | 'new')} />
    </div>
    <FormGrid>
      {serviceMode === 'catalog' ? (<>
        <SelectAddField label={T("الخدمة")} value={service.catalog}
          addLabel={T("إضافة خدمة جديدة")}
          onAdd={() => { setServiceMode('new');
            setService({ ...service, catalog: '', description: '', price: '' }); }}
          options={[{ value: '', label: T('— اختر الخدمة —') },
            ...catalogServices.rows.map(r => ({
              value: r.id, label: T('{0} ({1} دج)', serviceName(r), Number(r.default_price).toLocaleString('fr-DZ')) }))]}
          onChange={e => {
            const svc = catalogServices.rows.find(r => r.id === e.target.value);
            setService({ ...service, catalog: e.target.value,
              description: serviceName(svc) ?? service.description,
              price: svc ? String(svc.default_price) : service.price });
          }} />
        <TextField label={T('اسم الخدمة')} value={service.description}
          onChange={e => setService({ ...service, description: e.target.value })} />
      </>) : (
        <TextField label={T('اسم الخدمة الجديدة')} value={service.description}
          onChange={e => setService({ ...service, description: e.target.value })} />
      )}
      <NumberField label={T("الكمية")} value={service.qty}
        onChange={e => setService({ ...service, qty: e.target.value })} />
      <NumberField label={T("سعرها للزبون HT")} value={service.price}
        onChange={e => setService({ ...service, price: e.target.value })} />
      <SelectField label={T("العامل المنفذ")} value={service.worker}
        onChange={e => setService({ ...service, worker: e.target.value })}
        options={[{ value: '', label: T('— بلا عامل —') },
          ...workers.rows.map(w => ({ value: w.id, label: w.name }))]} />
      <NumberField label={T("أجرة العامل")} value={service.fee}
        onChange={e => setService({ ...service, fee: e.target.value })} />
    </FormGrid>
    <Button variant="gold" onClick={() => void addService()} icon="plus">{T("إضافة خدمة")}</Button>
  </>;
}

/** نافذة إضافة خدمة. */
export function AddServiceDialog({ workOrderId, onClose, onAdded }: {
  workOrderId: string; onClose: () => void; onAdded: () => void;
}) {
  return (
    <Modal title={T("إضافة خدمة")} onClose={onClose} wide
      actions={<Button onClick={onClose} icon="x">{T("إغلاق")}</Button>}>
      <AddServiceForm workOrderId={workOrderId} onAdded={onAdded} />
    </Modal>
  );
}

/** @deprecated نافذة الإصلاح: لم تعد تُفتح من أي مكان (طلب dear تعطيلها دون حذفها
    لعلنا نرجع لها). عملياتها صارت في بطاقة المهمة عبر AddPartDialog/AddServiceDialog.
    القطع المركبة، قطع يجب طلبها، تسعير الخدمات.
    Each line: from catalog / new saved to catalog / name only; editable.
    detail comes from api.job_card; onChanged reloads it. */
export function RepairWindow({ workOrderId, detail, onClose, onChanged }: {
  workOrderId: string; detail: any; onClose: () => void; onChanged: () => void;
}) {
  const toast = useToast();
  const catalogServices = useView('services');
  const workers = useView('worker_today');
  const [warn, setWarn] = useState<{ msg: string; retry: () => Promise<void> } | null>(null);
  const [editPart, setEditPart] = useState<Row | null>(null);
  const [editService, setEditService] = useState<Row | null>(null);
  const [deleteLine, setDeleteLine] = useState<{ kind: 'product' | 'service'; row: Row } | null>(null);
  const parts: Row[] = detail?.parts ?? [];
  const serviceName = (r?: Row) => (r ? ((isFr() && r.name_fr) ? r.name_fr : r.name_ar) : undefined);
  const services: Row[] = detail?.services ?? [];

  // fn returning false means "warning shown, awaiting confirm": no success
  // toast and no reload until the user actually confirms.
  const run = async (fn: () => Promise<boolean | void>, okMsg: string) => {
    try {
      if (await fn() === false) return;
      toast(okMsg, 'ok'); onChanged();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const withNegativeWarn = async (call: (c: boolean) => Promise<unknown>,
    retry: () => Promise<void>): Promise<boolean> => {
    try { await call(false); return true; }
    catch (e: any) {
      const msg = errMsg(e);
      if (msg.includes('GM_STOCK_NEGATIVE')) { setWarn({ msg, retry }); return false; }
      throw e;
    }
  };
  const setStatus = (partId: string, status: string, confirm = false): Promise<void> => {
    const call = (c: boolean) => client.call('set_part_install_status', [partId, status, c]);
    return run(async () => {
      if (confirm) { await call(true); setWarn(null); return true; }
      return withNegativeWarn(call, () => setStatus(partId, status, true));
    }, T('حُدّثت حالة القطعة'));
  };

  const doDelete = () => {
    if (!deleteLine) return;
    const { kind, row } = deleteLine;
    return run(async () => {
      await client.call('delete_work_order_line', [kind, row.id]);
      setDeleteLine(null);
    }, T('حُذف السطر'));
  };

  const partRows = (statuses: string[]) => parts.filter(p => statuses.includes(p.install_status));
  const partList = (rows: Row[], actions: (p: Row) => ReactNode) =>
    rows.length === 0 ? <div className="gm-muted">{T("لا قطع")}</div> : (
      <div className="gm-stack">
        {rows.map(p => (
          <div key={p.id} className="gm-line">
            <div className="gm-line__main">
              <span className="gm-line__title">{p.description ?? p.name} <span className="gm-line__qty">× {p.quantity}</span></span>
              <span className="gm-line__sub"><Money value={Number(p.unit_price) * Number(p.quantity)} /></span>
            </div>
            <div className="gm-line__tags">
              {sourceBadge(p.product_id)}
              <StatusBadge status={p.install_status} label={st(p.install_status)} />
            </div>
            <div className="gm-line__actions">
              {actions(p)}
              <Button size="sm" onClick={() => setEditPart(p)} icon="pencil">{T("تعديل")}</Button>
              <Button size="sm" variant="danger"
                onClick={() => setDeleteLine({ kind: 'product', row: p })} icon="trash">{T("حذف")}</Button>
            </div>
          </div>
        ))}
      </div>
    );
  return <>
    <Modal title={T("نافذة الإصلاح")} subtitle={T("قطع مركبة · قطع يجب طلبها · تسعير الخدمات — كل سطر قابل للتعديل")}
      onClose={onClose} wide
      actions={<Button onClick={onClose} icon="x">{T("إغلاق")}</Button>}>
      <div className="gm-rw">
        <section className="gm-panel">
          <h3 className="gm-panel__title">{T("القطع المركبة")}</h3>
          {partList(partRows(['installed']), () => null)}
          <div className="gm-panel__add"><AddPartForm workOrderId={workOrderId} status="installed" onAdded={onChanged} /></div>
        </section>

        <section className="gm-panel">
          <h3 className="gm-panel__title">{T("قطع يجب طلبها / تنتظر التركيب")}</h3>
          {partList(partRows(['to_order', 'waiting_install']), p => <>
            {p.install_status === 'to_order' &&
              <Button size="sm" onClick={() => void setStatus(p.id, 'waiting_install')}>
                {T("وصلت، تنتظر التركيب")}</Button>}
            <Button size="sm" variant="gold" onClick={() => void setStatus(p.id, 'installed')}>
              {T("رُكّبت الآن")}</Button>
          </>)}
          <div className="gm-panel__add"><AddPartForm workOrderId={workOrderId} status="to_order" onAdded={onChanged} /></div>
          <div className="gm-panel__hint gm-muted">
            {T("القطعة المطلوبة لا تحجز مخزونًا ولا تُفوتر حتى تُركَّب، وعند تركيبها يُخصم المخزون بتحذير إن نزل تحت الصفر.")}
            {T("السطر الحر «اسم فقط» لا يمس المخزون أبدًا ويُفوتر بسعره المدخل.")}
          </div>
        </section>

        <section className="gm-panel">
          <h3 className="gm-panel__title">{T("تسعير الخدمات")}</h3>
          {services.length === 0 ? <div className="gm-muted">{T("لا خدمات بعد")}</div> : (
            <div className="gm-stack">
              {services.map(sv => {
                const svc = sv.service_id ? catalogServices.rows.find(r => r.id === sv.service_id) : undefined;
                const title = serviceName(svc) ?? sv.description;
                const workerName = sv.worker_name
                  ?? workers.rows.find(w => w.id === sv.worker_id)?.name;
                return (
                <div key={sv.id} className="gm-line">
                  <div className="gm-line__main">
                    <span className="gm-line__title">{title} <span className="gm-line__qty">× {sv.quantity}</span></span>
                    {(workerName || sv.worker_fee) && (
                      <span className="gm-line__sub">
                        {workerName ? T('العامل: {0}', workerName) : ''}
                        {sv.worker_fee ? T(' · أجرته {0} دج', Number(sv.worker_fee).toLocaleString('fr-DZ')) : ''}
                      </span>
                    )}
                  </div>
                  <div className="gm-line__tags">{sourceBadge(sv.service_id)}</div>
                  <Money value={Number(sv.customer_price) * Number(sv.quantity)} />
                  <div className="gm-line__actions">
                    <Button size="sm" onClick={() => setEditService(sv)} icon="pencil">{T("تعديل")}</Button>
                    <Button size="sm" variant="danger"
                      onClick={() => setDeleteLine({ kind: 'service', row: sv })} icon="trash">{T("حذف")}</Button>
                  </div>
                </div>
                );
              })}
            </div>
          )}
          <div className="gm-panel__add">
            <AddServiceForm workOrderId={workOrderId} onAdded={onChanged} />
          </div>
        </section>
      </div>
    </Modal>
    {editPart && <EditPartDialog part={editPart} onClose={() => setEditPart(null)}
      onSaved={onChanged} />}
    {editService && <EditServiceDialog service={editService} workers={workers.rows}
      onClose={() => setEditService(null)} onSaved={onChanged} />}
    {deleteLine && <ConfirmDialog title={T("حذف السطر؟")} danger
      body={T('سيُحذف «{0}» من الإصلاح{1}.',
        deleteLine.row.description ?? deleteLine.row.name,
        deleteLine.kind === 'product' && deleteLine.row.install_status === 'installed'
          ? T(' ويُعاد للمخزون ما خُصم منه') : '')}
      confirmLabel={T("حذف")} cancelLabel={T("إلغاء")}
      onConfirm={() => void doDelete()} onCancel={() => setDeleteLine(null)} />}
    {warn && <WarningConfirmDialog title={T("تحذير: مخزون سالب")} detail={warn.msg}
      confirmLabel={T("المتابعة رغم السالب")} cancelLabel={T("إلغاء")}
      onConfirm={() => void warn.retry()} onCancel={() => setWarn(null)} />}
  </>;
}

/* ---------------- Repairs with tabs ---------------- */
export function Repairs({ openJob }: { openJob: OpenJob }) {
  const toast = useToast();
  const [tab, setTab] = useState<'ongoing' | 'scheduled' | 'done' | 'delivered'>('ongoing');
  const ongoing = useView('repairs_ongoing');
  const scheduled = useView('repairs_scheduled_today');
  const done = useView('repairs_done');
  const delivered = useView('repairs_delivered_today');
  const workersView = useView('worker_today');
  const customers = useView('customer_balances');
  const vehicles = useView('vehicles');
  const [open, setOpen] = useState(false);
  const [addCustomer, setAddCustomer] = useState(false);
  const [addVehicle, setAddVehicle] = useState(false);
  const [form, setForm] = useState({ customer: '', vehicle: '', priority: 'normal', odometer: '' });
  const [picked, setPicked] = useState<string[]>([]);
  const [confirmStatus, setConfirmStatus] = useState<
    { w: Row; status: 'ready' | 'delivered'; invStatus?: string | null;
      remaining?: number | null } | null>(null);
  const reloadAll = () => Promise.all(
    [ongoing.reload(), scheduled.reload(), done.reload(), delivered.reload()]);
  const start = async () => {
    if (!form.customer || !form.vehicle) { toast(T('اختر الزبون والسيارة من القاعدة'), 'err'); return; }
    try {
      const r = await client.call('start_repair',
        [form.customer, form.vehicle, picked, null, form.priority,
         form.odometer ? Number(form.odometer) : null, null]);
      setOpen(false);
      setForm({ customer: '', vehicle: '', priority: 'normal', odometer: '' }); setPicked([]);
      toast(T('بدأ الإصلاح، أمر {0}/{1} وفُتحت بطاقة المهمة', r.year, r.number), 'ok');
      await reloadAll();
      openJob({ jobId: r.job_id ?? null, workOrderId: r.id ?? null });
    } catch (e: any) { toast(String(e?.message ?? e), 'err'); }
  };
  const startFromAppointment = async (a: Row) => {
    try {
      const r = await client.call('start_repair',
        [a.customer_id, a.vehicle_id, [], a.id, a.priority ?? 'normal', null, null]);
      toast(T('بدأ الإصلاح، أمر {0}/{1}', r.year, r.number), 'ok');
      await reloadAll(); setTab('ongoing');
    } catch (e: any) { toast(String(e?.message ?? e), 'err'); }
  };
  const setStatus = async (w: Row, status: string) => {
    try {
      await client.call('set_work_order_status', [w.id, status, null]);
      toast(T('حُدّثت الحالة'), 'ok'); await reloadAll();
      if (status === 'ready') openRepairJob(openJob, w);
    } catch (e: any) {
      if (errMsg(e).includes('GM_INVOICE_NOT_APPROVED')) {
        toast(T('لا تسليم قبل مراجعة واعتماد الفاتورة'), 'err');
        openRepairJob(openJob, w);
      } else toast(errMsg(e), 'err');
    }
  };
  /** «تم إصلاحها» and «تسليم» never run directly: a confirmation shows
      customer/vehicle (and, for delivery, invoice status + remaining
      debt) first. Delivery stays blocked before invoice approval —
      the block message + job card replace the confirmation. */
  const askStatus = async (w: Row, status: 'ready' | 'delivered') => {
    if (status === 'ready') { setConfirmStatus({ w, status }); return; }
    let invStatus: string | null = w.invoice_status ?? null;
    let remaining: number | null =
      w.invoice_remaining != null ? Number(w.invoice_remaining) : null;
    if (!invStatus || remaining == null) {
      try {
        if (w.job_id) {
          const detail = await client.call('job_card', [w.job_id]);
          invStatus = invStatus ?? detail?.invoice?.status ?? null;
          if (remaining == null && detail?.invoice?.remaining != null)
            remaining = Number(detail.invoice.remaining);
        }
        if (!invStatus || remaining == null) {
          const invoices = await client.view('invoice_balances');
          const inv = invoices.find(r => r.work_order_id === w.id);
          invStatus = invStatus ?? inv?.status ?? null;
          if (remaining == null && inv?.remaining != null)
            remaining = Number(inv.remaining);
        }
      } catch { /* blocked below; the card opens for review either way */ }
    }
    if (invStatus !== 'approved') {
      toast(T('لا تسليم قبل مراجعة واعتماد الفاتورة'), 'err');
      openRepairJob(openJob, w);
      return;
    }
    setConfirmStatus({ w, status, invStatus, remaining });
  };
  const resumeRepair = async (id: string) => {
    try {
      await client.call('reopen_work_order', [id]);
      toast(T('استُؤنف الإصلاح'), 'ok'); await reloadAll(); setTab('ongoing');
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const repairCards = (rows: Row[], actions: (w: Row) => ReactNode) => (
    <div className="gm-grid gm-repairs-grid">
      {rows.map((w, i) => (
        <div key={w.id} className={`gm-repair-item${i === 0 ? ' is-selected' : ''}`}>
          <RepairCard title={`${w.make} ${w.model} — ${w.customer_name}`}
            status={w.status} statusLabel={st(w.status)}
            detail={`${w.plate} · ${T('أمر {0}/{1}', w.year, w.number)}`}
            meta={repairMeta(w)}
            workers={workersOf(w)} remaining={Number(w.total_ht)}
            onOpen={() => openRepairJob(openJob, w)} />
          <div className="gm-repair-actions">{actions(w)}</div>
        </div>
      ))}
      {rows.length === 0 && <Card><EmptyState text={T("لا شيء هنا")} /></Card>}
    </div>
  );
  const customerVehicles = vehicles.rows.filter(v => v.customer_id === form.customer);
  const openNew = () => {
    const dc = customers.rows.find(isDefaultCustomer);
    const dv = dc && vehicles.rows.find(v => v.customer_id === dc.id && isDefaultVehicle(v));
    setForm(f => ({ ...f, customer: dc?.id ?? '', vehicle: dv?.id ?? '' }));
    setOpen(true);
  };
  const tabRows = tab === 'ongoing' ? ongoing.rows : tab === 'done' ? done.rows
    : tab === 'delivered' ? delivered.rows : scheduled.rows;
  return <Page buttons={[
      { color: '#F59E0B', title: T('الجارية'), icon: 'wrench', active: tab === 'ongoing',
        badge: ongoing.rows.length, callback: () => setTab('ongoing') },
      { color: '#16A34A', title: T('جاهزة'), icon: 'check', active: tab === 'done',
        badge: done.rows.length, callback: () => setTab('done') },
      { color: '#64748B', title: T('سُلّمت'), icon: 'check', active: tab === 'delivered',
        badge: delivered.rows.length, callback: () => setTab('delivered') },
      { color: '#3B82F6', title: T('مجدولة'), icon: 'calendar', active: tab === 'scheduled',
        badge: scheduled.rows.length, callback: () => setTab('scheduled') },
      { separator: true },
      { color: '#F59E0B', title: T('بداية إصلاح سيارة'), icon: 'plus', hot: true, callback: openNew },
      { color: '#0EA5E9', title: T('تحديث'), icon: 'refresh', callback: () => void reloadAll() },
    ]}
    info={<InfoChip>Σ <Money value={tabRows.reduce((sum, r) => sum + Number(r.total_ht ?? 0), 0)} /></InfoChip>}
    infoRight={<InfoChip>{T('التحديد')}: {tabRows.length}</InfoChip>}>
    {tab === 'ongoing' && repairCards(ongoing.rows, w => <>
      <Button size="sm" variant="primary" onClick={() => openRepairJob(openJob, w)} icon="clipboard">{T("بطاقة المهمة")}</Button>
      <Button size="sm" title={T("إيقاف: بانتظار قطعة")} onClick={() => void setStatus(w, 'waiting_part')} icon="package">{T("إيقاف: بانتظار قطعة")}</Button>
      <Button size="sm" variant="gold" className="gm-repair-actions__full" onClick={() => void askStatus(w, 'ready')} icon="check">{T("تم إصلاحها")}</Button>
    </>)}
    {tab === 'scheduled' && (
      <div className="gm-stack gm-scheduled-list">
        {scheduled.rows.map(a => (
          <JobRow key={a.id} time={fmtTime(a.starts_at)}
            onOpen={() => openAppointmentJob(openJob, a)}
            title={`${a.customer_name} — ${a.make} ${a.model} ${a.plate ?? ''}`}
            detail={`${a.reason ?? ''}${a.duration_minutes ? ` · ${fmtDuration(a.duration_minutes)}` : ''}`}
            status={a.priority === 'urgent' ? 'urgent' : a.status}
            statusLabel={a.priority === 'urgent' ? T('عاجل') : st(a.status)}
            actions={<>
              <Button size="sm" variant="primary" onClick={() => openAppointmentJob(openJob, a)} icon="clipboard">{T("بطاقة المهمة")}</Button>
              <Button size="sm" variant="gold" onClick={() => void startFromAppointment(a)} icon="play">
                {T("بداية الإصلاح")}</Button>
            </>} />
        ))}
        {scheduled.rows.length === 0 && <Card><EmptyState text={T("لا مواعيد مبرمجة اليوم")} /></Card>}
      </div>
    )}
    {tab === 'done' && repairCards(done.rows, w => <>
      <Button size="sm" variant="primary" onClick={() => openRepairJob(openJob, w)} icon="clipboard">{T("بطاقة المهمة")}</Button>
      <Button size="sm" onClick={() => void resumeRepair(w.id)} icon="play">{T("استئناف الإصلاح")}</Button>
      <Button size="sm" variant="gold" className="gm-repair-actions__full" onClick={() => void askStatus(w, 'delivered')} icon="check">{T("تسليم")}</Button>
    </>)}
    {tab === 'delivered' && repairCards(delivered.rows, w => <>
      <Button size="sm" variant="primary" onClick={() => openRepairJob(openJob, w)} icon="clipboard">{T("بطاقة المهمة")}</Button>
      <Button size="sm" onClick={() => void resumeRepair(w.id)} icon="play">{T("استئناف الإصلاح")}</Button>
      <span className="gm-muted gm-repair-actions__full gm-repair-delivered">{T("سُلّمت")} {fmtTime(w.delivered_at)}</span>
    </>)}
    {open && <Modal title={T("بداية إصلاح سيارة")} subtitle={T("اختر الزبون والسيارة من القاعدة والعمال المنفذين")}
      onClose={() => setOpen(false)} wide
      actions={<><Button onClick={() => setOpen(false)} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => void start()}>{T("بدء الإصلاح وفتح بطاقة المهمة")}</Button></>}>
      <FormGrid>
        <SelectAddField label={T("الزبون")} value={form.customer} addLabel={T("إضافة زبون جديد")}
          onAdd={() => setAddCustomer(true)}
          onChange={e => setForm({ ...form, customer: e.target.value, vehicle: '' })}
          options={[{ value: '', label: T('— اختر الزبون —') },
            ...defaultsFirst(customers.rows, isDefaultCustomer).map(c => ({ value: c.id,
              label: customerOptionLabel(c, ` (${st(c.customer_type ?? 'walk_in')})`) }))]} />
        <SelectAddField label={T("السيارة")} value={form.vehicle} addLabel={T("إضافة سيارة جديدة")}
          onAdd={() => setAddVehicle(true)}
          onChange={e => setForm({ ...form, vehicle: e.target.value })}
          options={[{ value: '', label: T('— اختر السيارة —') },
            ...defaultsFirst(customerVehicles, isDefaultVehicle).map(v => ({ value: v.id,
              label: isDefaultVehicle(v) ? `${T('<سيارة>')} (${T('افتراضي')})`
                : `${v.make} ${v.model} — ${v.plate}` }))]} />
        <NumberField label={T("عدّاد الكيلومترات")} value={form.odometer}
          onChange={e => setForm({ ...form, odometer: e.target.value })} />
        <SelectField label={T("الأولوية")} value={form.priority}
          onChange={e => setForm({ ...form, priority: e.target.value })}
          options={[{ value: 'normal', label: T('عادي') }, { value: 'urgent', label: T('عاجل') }]} />
      </FormGrid>
      <SectionTitle>{T("العمال المنفذون")}</SectionTitle>
      <WorkerChips workers={workersView.rows.map(w => ({ id: w.id, name: w.name }))}
        selected={picked}
        onToggle={id => setPicked(p => p.includes(id) ? p.filter(x => x !== id) : [...p, id])} />
    </Modal>}
    {confirmStatus && <ConfirmDialog
      title={confirmStatus.status === 'ready'
        ? T("تأكيد: تم إصلاحها؟") : T("تأكيد التسليم؟")}
      body={<>
        <InfoRow label={T("الزبون")}>{confirmStatus.w.customer_name}</InfoRow>
        <InfoRow label={T("السيارة")}>
          {confirmStatus.w.make} {confirmStatus.w.model} · {confirmStatus.w.plate}
        </InfoRow>
        <InfoRow label={T("أمر الإصلاح")}>
          {confirmStatus.w.year}/{confirmStatus.w.number}
        </InfoRow>
        {confirmStatus.status === 'delivered' && <>
          <InfoRow label={T("حالة الفاتورة")}>{st(confirmStatus.invStatus ?? 'approved')}</InfoRow>
          {confirmStatus.remaining != null &&
            <InfoRow label={T("المتبقي")}>
              <Money value={confirmStatus.remaining} />
            </InfoRow>}
          <div className="gm-muted gm-mt">
            {confirmStatus.remaining != null && confirmStatus.remaining > 0
              ? T("ستُسلَّم السيارة مع بقاء الدين مسجلاً على الزبون.")
              : T("ستُسلَّم السيارة للزبون.")}
          </div>
        </>}
        {confirmStatus.status === 'ready' &&
          <div className="gm-muted gm-mt">
            {T("ستُعلَّم السيارة جاهزة وتُفتح بطاقة المهمة لمراجعة الفاتورة.")}
          </div>}
      </>}
      confirmLabel={confirmStatus.status === 'ready' ? T("تأكيد الإصلاح") : T("تأكيد التسليم")}
      cancelLabel={T("إلغاء")}
      onConfirm={() => {
        const c = confirmStatus; setConfirmStatus(null);
        void setStatus(c.w, c.status);
      }}
      onCancel={() => setConfirmStatus(null)} />}
    {addCustomer && <AddCustomerModal onClose={() => setAddCustomer(false)}
      onCreated={async id => {
        setAddCustomer(false); await customers.reload();
        setForm(f => ({ ...f, customer: id, vehicle: '' }));
      }} />}
    {addVehicle && <AddVehicleModal customerId={form.customer}
      onClose={() => setAddVehicle(false)}
      onCreated={async id => {
        setAddVehicle(false); await vehicles.reload();
        setForm(f => ({ ...f, vehicle: id }));
      }} />}
  </Page>;
}

/* ---------------- Job card (بطاقة المهمة) ---------------- */
export function JobCardPopup({ jobId, workOrderId, appointmentId, onClose }: {
  jobId?: string | null; workOrderId?: string | null;
  appointmentId?: string | null; onClose: () => void;
}) {
  const toast = useToast();
  const [selected, setSelected] = useState<string | null>(jobId ?? null);
  const [detail, setDetail] = useState<any>(null);
  const [printing, setPrinting] = useState<false | 'invoice'>(false);
  const [confirmWo, setConfirmWo] = useState<'ready' | 'delivered' | null>(null);
  const jobWorkers = useView('worker_today');
  const settings = useView('settings');
  const workshopName = settings.rows[0]?.workshop_name || T('الورشة');
  const [invTva, setInvTva] = useState<'without' | 'with'>('without');
  const [editPart, setEditPart] = useState<Row | null>(null);
  const [editService, setEditService] = useState<Row | null>(null);
  const [deleteLine, setDeleteLine] = useState<{ kind: 'product' | 'service'; row: Row } | null>(null);
  const reloadDetail = () => { void resolveAndLoad(); };
  const [photos, setPhotos] = useState<PickedPhoto[]>([]);
  const [payAmount, setPayAmount] = useState('');
  const [attachPreview, setAttachPreview] = useState<Row | null>(null);
  const [addPartOpen, setAddPartOpen] = useState(false);
  const [addServiceOpen, setAddServiceOpen] = useState(false);
  const [partWarn, setPartWarn] = useState<{ msg: string; retry: () => Promise<void> } | null>(null);
  const [postponeWhen, setPostponeWhen] = useState('');
  const closeCard = () => { setDetail(null); setPayAmount(''); setPostponeWhen(''); onClose(); };
  /** Last-resort detail built from views when no job row exists for the
      work order/appointment: the card must open regardless, and invoice
      review/approval, lines and status actions all work from the
      work order id. */
  const synthesizeDetail = useCallback(async () => {
    const view = async (name: string): Promise<Row[]> => {
      try { return await client.view(name); } catch { return []; }
    };
    const [ongoing, done, delivered, current, invoices, customers, vehicles,
           scheduled, appointments, attachments] = await Promise.all([
      view('repairs_ongoing'), view('repairs_done'),
      view('repairs_delivered_today'), view('current_repairs'),
      view('invoice_balances'), view('customer_balances'), view('vehicles'),
      view('scheduled_repairs'), view('appointments_all'), view('attachments'),
    ]);
    const woRow = [...ongoing, ...done, ...delivered, ...current]
      .find(r => r.id === workOrderId) ?? null;
    const apptRow = [...scheduled, ...appointments]
      .find(r => r.id === appointmentId) ?? null;
    const base = woRow ?? apptRow;
    if (!base) return null;
    const custRow = customers.find(r => r.id === base.customer_id) ?? null;
    const vehRow = vehicles.find(r => r.id === base.vehicle_id) ?? null;
    const invRow = woRow
      ? invoices.find(r => r.work_order_id === woRow.id) ?? null : null;
    return {
      synthetic: true,
      job: {
        id: jobId ?? woRow?.id ?? apptRow?.id,
        number: base.number ?? '—', year: base.year ?? new Date().getFullYear(),
        status: base.status, customer_id: base.customer_id,
        customer_name: base.customer_name, customer_type: custRow?.customer_type,
        vehicle_id: base.vehicle_id, make: base.make, model: base.model,
        plate: base.plate, appointment_id: apptRow?.id ?? null,
        work_order_id: woRow?.id ?? null, invoice_id: invRow?.id ?? null,
        created_at: base.created_at ?? base.starts_at ?? new Date().toISOString(),
      },
      customer: custRow, vehicle: vehRow, appointment: apptRow,
      work_order: woRow, services: [], parts: [], waiting_parts: [],
      invoice: invRow,
      photos: attachments.filter(a =>
        (woRow && a.owner_type === 'work_order' && a.owner_id === woRow.id) ||
        (apptRow && a.owner_type === 'appointment' && a.owner_id === apptRow.id)),
    };
  }, [jobId, workOrderId, appointmentId]);
  const resolveAndLoad = useCallback(async () => {
    // 1) Direct job id. 2) Lookup in the jobs view by work order /
    // appointment. 3) job_card by work order/appointment id (demo and
    // newer DBs resolve it). 4) Synthesized detail — never unavailable.
    let id = jobId ?? null;
    if (!id && (workOrderId || appointmentId)) {
      try {
        const jobs = await client.view('jobs');
        id = jobs.find(j =>
          (workOrderId && j.work_order_id === workOrderId) ||
          (appointmentId && j.appointment_id === appointmentId))?.id ?? null;
      } catch { /* fall through */ }
    }
    for (const candidate of [id, workOrderId, appointmentId]) {
      if (!candidate) continue;
      try {
        const detail = await client.call('job_card', [candidate]);
        if (detail?.job) {
          setSelected(detail.job.id ?? candidate);
          setDetail(detail);
          return;
        }
      } catch { /* try next candidate / synthesize */ }
    }
    const synthesized = await synthesizeDetail();
    if (synthesized) {
      setSelected(synthesized.job.id ?? null);
      setDetail(synthesized);
    } else {
      toast(T('تعذّر فتح بطاقة المهمة'), 'err');
      setDetail(null);
    }
  }, [jobId, workOrderId, appointmentId, synthesizeDetail, toast]);
  useEffect(() => { void resolveAndLoad(); }, [resolveAndLoad]);
  const load = useCallback(async (_id: string) => {
    await resolveAndLoad();
  }, [resolveAndLoad]);
  const job = detail?.job; const cust = detail?.customer; const veh = detail?.vehicle;
  const appt = detail?.appointment; const wo = detail?.work_order; const inv = detail?.invoice;
  const services: Row[] = detail?.services ?? [];
  const parts: Row[] = detail?.parts ?? [];
  const serviceName = (r?: Row) => (r ? ((isFr() && r.name_fr) ? r.name_fr : r.name_ar) : undefined);
  const waiting: Row[] = detail?.waiting_parts ??
    parts.filter(p => p.install_status !== 'installed');
  const jobPhotos: Row[] = detail?.photos ?? [];
  const addPhotos = async () => {
    if (!selected || photos.length === 0) return;
    try {
      await registerPhotos(photos,
        detail?.synthetic && wo ? 'work_order' : 'job',
        detail?.synthetic && wo ? wo.id : selected);
      setPhotos([]); toast(T('أُضيفت الصور إلى بطاقة المهمة'), 'ok');
      await load(selected);
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const createInvoice = async () => {
    if (!wo || inv) return;
    try {
      await client.call('create_invoice_draft',
        [cust?.id ?? job?.customer_id, wo.id, null, invTva === 'with']);
      toast(T('أُنشئت مسودة الفاتورة'), 'ok');
      if (selected) await load(selected);
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const refreshCard = async () => { if (selected) await load(selected); };
  const startRepairFromCard = async () => {
    if (!appt) return;
    try {
      const r = await client.call('start_repair',
        [appt.customer_id ?? cust?.id ?? job?.customer_id,
         appt.vehicle_id ?? veh?.id ?? job?.vehicle_id, [], appt.id,
         appt.priority ?? 'normal', null, null]);
      toast(T('بدأ الإصلاح، أمر {0}/{1}', r.year, r.number), 'ok');
      await refreshCard();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const postponeFromCard = async () => {
    if (!appt) return;
    const when = new Date(postponeWhen);
    if (!postponeWhen || Number.isNaN(when.getTime())) {
      toast(T('حدد تاريخ الموعد ووقته'), 'err'); return;
    }
    try {
      await client.call('postpone_appointment', [appt.id, when.toISOString(), null, 'customer']);
      setPostponeWhen(''); toast(T('أُجّل الموعد وسُجّل في سجله'), 'ok');
      await refreshCard();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  /** Confirmation before «تم إصلاحها» / «تسليم» from the card too;
      delivery blocked before approval shows the block, no confirmation. */
  const askWoStatus = (status: 'ready' | 'delivered') => {
    if (status === 'delivered' && inv?.status !== 'approved') {
      toast(T('لا تسليم قبل مراجعة واعتماد الفاتورة'), 'err'); return;
    }
    setConfirmWo(status);
  };
  const setWoStatus = async (status: string) => {
    if (!wo) return;
    if (status === 'delivered' && inv?.status !== 'approved') {
      toast(T('لا تسليم قبل مراجعة واعتماد الفاتورة'), 'err'); return;
    }
    try {
      await client.call('set_work_order_status', [wo.id, status, null]);
      toast(T('حُدّثت الحالة'), 'ok'); await refreshCard();
    } catch (e: any) {
      toast(errMsg(e).includes('GM_INVOICE_NOT_APPROVED')
        ? T('لا تسليم قبل مراجعة واعتماد الفاتورة') : errMsg(e), 'err');
    }
  };
  const resumeRepairFromCard = async () => {
    if (!wo) return;
    try {
      await client.call('reopen_work_order', [wo.id]);
      toast(T('استُؤنف الإصلاح'), 'ok'); await refreshCard();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const approveInvoiceFromCard = async () => {
    if (!inv) return;
    try {
      const r = await client.call('approve_invoice', [inv.id]);
      toast(T('اعتُمدت الفاتورة {0}', r.number), 'ok'); await refreshCard();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const reopenInvoiceFromCard = async () => {
    if (!inv) return;
    try {
      await client.call('reopen_invoice', [inv.id]);
      toast(T('أُعيد فتح الفاتورة'), 'ok'); await refreshCard();
    } catch (e: any) {
      toast(errMsg(e).includes('GM_INVOICE_HAS_PAYMENTS')
        ? T('لا يمكن إعادة الفتح بعد قبض دفعات') : errMsg(e), 'err');
    }
  };
  const setPartStatus = async (partId: string, status: string, confirm = false): Promise<void> => {
    try {
      await client.call('set_part_install_status', [partId, status, confirm]);
      setPartWarn(null); toast(T('حُدّثت حالة القطعة'), 'ok'); await refreshCard();
    } catch (e: any) {
      const msg = errMsg(e);
      if (!confirm && msg.includes('GM_STOCK_NEGATIVE')) {
        setPartWarn({ msg, retry: () => setPartStatus(partId, status, true) });
      } else toast(msg, 'err');
    }
  };
  const recordPaymentFromCard = async () => {
    if (!inv) return;
    const amount = Number(payAmount);
    if (!(amount > 0) || amount > Number(inv.remaining)) {
      toast(T('أدخل مبلغاً أكبر من صفر ولا يتجاوز المتبقي'), 'err'); return;
    }
    try {
      await client.call('record_customer_payment',
        [cust?.id ?? job?.customer_id, amount, 'cash',
         [{ invoice_id: inv.id, amount }]]);
      setPayAmount(''); toast(T('سُجّلت الدفعة'), 'ok'); await refreshCard();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const serviceLines = services.map(sv => ({
    description: sv.description, qty: Number(sv.quantity),
    amount: Number(sv.customer_price) * Number(sv.quantity) }));
  const installedLines = parts.filter(p => p.install_status === 'installed').map(p => ({
    description: p.name, qty: Number(p.quantity),
    amount: Number(p.unit_price) * Number(p.quantity) }));
  const totalHt = [...serviceLines, ...installedLines].reduce((s, l) => s + l.amount, 0);
  return <>
    {detail && job && (
    <Modal xl title={`${T("بطاقة المهمة")} ${job.year}/${job.number}`}
      subtitle={`${cust?.name ?? job.customer_name} — ${veh ? `${veh.make} ${veh.model}` : `${job.make} ${job.model}`} · ${veh?.plate ?? job.plate}`}
      onClose={closeCard}>
      <div className="gm-actions gm-mb">
        {appt && !wo && ['booked', 'arrived'].includes(appt.status) &&
          <Button variant="gold" onClick={() => void startRepairFromCard()} icon="play">{T("بداية الإصلاح")}</Button>}
        {wo && wo.status === 'in_repair' &&
          <Button onClick={() => void setWoStatus('waiting_part')} icon="package">{T("إيقاف: بانتظار قطعة")}</Button>}
        {wo && ['in_repair', 'waiting_part'].includes(wo.status) &&
          <Button onClick={() => askWoStatus('ready')} icon="check">{T("تم إصلاحها")}</Button>}
        {wo && wo.status === 'ready' &&
          <Button variant="gold" onClick={() => askWoStatus('delivered')} icon="check">{T("تسليم")}</Button>}
        {wo && ['ready', 'delivered'].includes(wo.status) &&
          <Button onClick={() => void resumeRepairFromCard()} icon="play">{T("استئناف الإصلاح")}</Button>}
        {inv && <Button onClick={() => setPrinting('invoice')} icon="printer">{T("طباعة الفاتورة")}</Button>}
        <Button onClick={closeCard} icon="x">{T("إغلاق")}</Button>
      </div>
      <div className="gm-grid">
        <Card title={T("الزبون والسيارة")}>
          <div className="gm-card__head">
            <Avatar name={cust?.name ?? job.customer_name} photo={cust?.photo_path} />
            <b>{cust?.name ?? job.customer_name}</b>
            <StatusBadge status={cust?.customer_type ?? job.customer_type ?? 'walk_in'}
              label={st(cust?.customer_type ?? job.customer_type ?? 'walk_in')} />
          </div>
          <InfoRow label={T("الهاتف")}>{cust?.phone ?? '—'}</InfoRow>
          <InfoRow label="Email">{cust?.email ?? '—'}</InfoRow>
          <InfoRow label={T("السيارة")}>{veh ? `${veh.make} ${veh.model}` : `${job.make} ${job.model}`}</InfoRow>
          <InfoRow label="Matricule">{veh?.plate ?? job.plate}</InfoRow>
          <InfoRow label={T("السنة / اللون")}>{veh?.year ?? '—'} / {veh?.color ?? '—'}</InfoRow>
          <InfoRow label="VIN">{veh?.vin ?? '—'}</InfoRow>
          <VehiclePhotos vehicleId={veh?.id ?? job.vehicle_id} />
        </Card>
        <Card title={T("الموعد")}>
          {appt ? <>
            <InfoRow label={T("الوقت")}>{fmtTime(appt.starts_at)}</InfoRow>
            <InfoRow label={T("المدة التقديرية")}>{fmtDuration(appt.duration_minutes) || '—'}</InfoRow>
            <InfoRow label={T("السبب")}>{appt.reason ?? '—'}</InfoRow>
            <InfoRow label={T("الحالة")}>{st(appt.status)}</InfoRow>
            {['booked', 'arrived'].includes(appt.status) && <>
              <TextField label={T("تأجيل إلى")} type="datetime-local"
                value={postponeWhen} onChange={e => setPostponeWhen(e.target.value)} />
              <div className="gm-actions gm-mt">
                <Button size="sm" onClick={() => void postponeFromCard()} icon="clock">{T("حفظ التأجيل")}</Button>
              </div>
            </>}
          </> : <div className="gm-muted">{T("لا موعد — بدأت المهمة بإصلاح مباشر")}</div>}
        </Card>
        <Card title={T("الإصلاح")}>
          {wo ? <>
            <InfoRow label={T("أمر الإصلاح")}>{wo.year}/{wo.number}</InfoRow>
            <InfoRow label={T("الحالة")}>{st(wo.status)}</InfoRow>
            <InfoRow label={T("العمال")}>{workersText(wo) || '—'}</InfoRow>
            <InfoRow label={T("المجموع HT")}><Money value={totalHt} /></InfoRow>
          </> : <div className="gm-muted">{T("لم يبدأ الإصلاح بعد")}</div>}
        </Card>
        <Card title={T("الفاتورة")}>
          {inv ? <>
            <InfoRow label={T("الرقم")}>{inv.number ? `${inv.year}/${inv.number}` : T('مسودة')}</InfoRow>
            {inv.customer_name &&
              <InfoRow label={T("الزبون")}>{inv.customer_name}</InfoRow>}
            <InfoRow label="TVA">{inv.with_tva ? T('بـ TVA') : T('بدون TVA')}</InfoRow>
            <InfoRow label={T("المجموع TTC")}><Money value={Number(inv.total_ttc)} /></InfoRow>
            <InfoRow label={T("المدفوع / المتبقي")}>
              <><Money value={Number(inv.paid)} /> / <Money value={Number(inv.remaining)} /></>
            </InfoRow>
            {inv.status === 'draft' &&
              <div className="gm-actions gm-mt">
                <Button variant="gold" onClick={() => void approveInvoiceFromCard()} icon="check">{T("اعتماد")}</Button>
              </div>}
            {inv.status === 'approved' && <>
              <div className="gm-actions gm-mt">
                <Button onClick={() => void reopenInvoiceFromCard()} icon="refresh">{T("إعادة فتح الفاتورة")}</Button>
              </div>
              {Number(inv.remaining) > 0 && <>
                <NumberField label={T("مبلغ الدفعة")} value={payAmount} min="0"
                  onChange={e => setPayAmount(e.target.value)} />
                <div className="gm-actions gm-mt">
                  <Button variant="gold" onClick={() => void recordPaymentFromCard()} icon="banknote">{T("تسجيل الدفعة")}</Button>
                </div>
              </>}
            </>}
          </> : wo ? <>
            <div className="gm-muted gm-mb">{T("لا فاتورة بعد")}</div>
            <div className="gm-actions">
              <SegmentedControl value={invTva} onChange={setInvTva} options={[
                { value: 'without', label: T('بدون TVA') },
                { value: 'with', label: T('بـ TVA') }]} />
              <Button variant="gold" onClick={() => void createInvoice()} icon="file-text">
                {T("إنشاء مسودة فاتورة")}</Button>
            </div>
          </> : <div className="gm-muted">{T("لا فاتورة بعد — تبدأ بعد بداية الإصلاح")}</div>}
        </Card>
      </div>
      <SectionTitle>{T("الخدمات والقطع المركبة")}</SectionTitle>
      {wo && <div className="gm-actions gm-mb">
        <Button variant="gold" onClick={() => setAddPartOpen(true)} icon="package">{T("إضافة قطعة")}</Button>
        <Button variant="gold" onClick={() => setAddServiceOpen(true)} icon="wrench">{T("إضافة خدمة")}</Button>
      </div>}
      <DataTable emptyText={T("لا خدمات ولا قطع مركبة بعد")}
        rows={[...services.map(sv => ({ ...sv, kind: T('خدمة'), lineKind: 'service' })),
               ...parts.filter(p => p.install_status === 'installed')
                 .map(p => ({ ...p, kind: T('قطعة مركبة'), lineKind: 'product',
                              description: p.description ?? p.name,
                              customer_price: p.unit_price }))] as Row[]}
        columns={[
          { key: 'kind', header: T('النوع'), render: r => <Badge tone="info">{r.kind}</Badge> },
          { key: 'desc', header: T('الوصف'), render: r => <b>{r.description}</b> },
          { key: 'src', header: T('المصدر'),
            render: r => sourceBadge(r.lineKind === 'service' ? r.service_id : r.product_id) },
          { key: 'worker', header: T('العامل'),
            render: r => r.lineKind === 'service'
              ? (r.worker_name
                  ?? jobWorkers.rows.find(w => w.id === r.worker_id)?.name ?? '—')
              : '—' },
          { key: 'qty', header: T('الكمية'), numeric: true, render: r => r.quantity },
          { key: 'amount', header: T('المبلغ HT'), numeric: true,
            render: r => <Money value={Number(r.customer_price) * Number(r.quantity)} /> },
          { key: 'act', header: '', render: r => (
            <span className="gm-actions">
              <Button size="sm" onClick={() =>
                r.lineKind === 'service' ? setEditService(r) : setEditPart(r)} icon="pencil">{T("تعديل")}</Button>
              <Button size="sm" variant="danger" onClick={() =>
                setDeleteLine({ kind: r.lineKind, row: r })} icon="trash">{T("حذف")}</Button>
            </span>) },
        ]} />
      <SectionTitle>{T("قطع تنتظر التركيب / يجب طلبها")}</SectionTitle>
      <DataTable emptyText={T("لا قطع منتظرة")} rows={waiting} columns={[
        { key: 'name', header: T('القطعة'), render: r => <b>{r.description ?? r.name}</b> },
        { key: 'src', header: T('المصدر'), render: r => sourceBadge(r.product_id) },
        { key: 'qty', header: T('الكمية'), numeric: true, render: r => r.quantity },
        { key: 'price', header: T('ثمن البيع HT'), numeric: true,
          render: r => <Money value={Number(r.unit_price)} /> },
        { key: 'status', header: T('الحالة'),
          render: r => <StatusBadge status={r.install_status} label={st(r.install_status)} /> },
        { key: 'act', header: '', render: r => (
          <span className="gm-actions">
            {r.install_status === 'to_order' &&
              <Button size="sm" onClick={() => void setPartStatus(r.id, 'waiting_install')}>{T("وصلت، تنتظر التركيب")}</Button>}
            <Button size="sm" variant="gold" onClick={() => void setPartStatus(r.id, 'installed')} icon="check">{T("رُكّبت الآن")}</Button>
            <Button size="sm" onClick={() => setEditPart(r)} icon="pencil">{T("تعديل")}</Button>
            <Button size="sm" variant="danger"
              onClick={() => setDeleteLine({ kind: 'product', row: r })} icon="trash">{T("حذف")}</Button>
          </span>) },
      ]} />
      <SectionTitle>{T("الصور")}</SectionTitle>
      <Card>
        <PhotoStrip photos={jobPhotos}
          onOpen={p => setAttachPreview(p as Row)} />
        <div className="gm-mt">
          <PhotoGallery label={T("إضافة صور للمهمة")} photos={photos} onChange={setPhotos} acceptAny />
          {photos.length > 0 &&
            <Button variant="gold" onClick={() => void addPhotos()} icon="image">{T("حفظ الصور في البطاقة")}</Button>}
        </div>
      </Card>
    </Modal>)}
    {attachPreview && <AttachmentPreview row={attachPreview}
      onClose={() => setAttachPreview(null)} />}
    {confirmWo && job && <ConfirmDialog
      title={confirmWo === 'ready' ? T("تأكيد: تم إصلاحها؟") : T("تأكيد التسليم؟")}
      body={<>
        <InfoRow label={T("الزبون")}>{cust?.name ?? job.customer_name}</InfoRow>
        <InfoRow label={T("السيارة")}>
          {veh ? `${veh.make} ${veh.model}` : `${job.make} ${job.model}`}
          {' · '}{veh?.plate ?? job.plate}
        </InfoRow>
        {wo && <InfoRow label={T("أمر الإصلاح")}>{wo.year}/{wo.number}</InfoRow>}
        {confirmWo === 'delivered' && inv && <>
          <InfoRow label={T("حالة الفاتورة")}>{st(inv.status)}</InfoRow>
          <InfoRow label={T("المتبقي")}><Money value={Number(inv.remaining)} /></InfoRow>
          <div className="gm-muted gm-mt">
            {Number(inv.remaining) > 0
              ? T("ستُسلَّم السيارة مع بقاء الدين مسجلاً على الزبون.")
              : T("ستُسلَّم السيارة للزبون.")}
          </div>
        </>}
        {confirmWo === 'ready' &&
          <div className="gm-muted gm-mt">
            {T("ستُعلَّم السيارة جاهزة لمراجعة الفاتورة ثم التسليم.")}
          </div>}
      </>}
      confirmLabel={confirmWo === 'ready' ? T("تأكيد الإصلاح") : T("تأكيد التسليم")}
      cancelLabel={T("إلغاء")}
      onConfirm={() => {
        const status = confirmWo; setConfirmWo(null);
        void setWoStatus(status);
      }}
      onCancel={() => setConfirmWo(null)} />}
    {editPart && <EditPartDialog part={editPart} onClose={() => setEditPart(null)}
      onSaved={reloadDetail} />}
    {addPartOpen && wo && <AddPartDialog workOrderId={wo.id}
      onClose={() => setAddPartOpen(false)} onAdded={() => void refreshCard()} />}
    {addServiceOpen && wo && <AddServiceDialog workOrderId={wo.id}
      onClose={() => setAddServiceOpen(false)} onAdded={() => void refreshCard()} />}
    {partWarn && <WarningConfirmDialog title={T("تحذير: مخزون سالب")} detail={partWarn.msg}
      confirmLabel={T("المتابعة رغم السالب")} cancelLabel={T("إلغاء")}
      onConfirm={() => void partWarn.retry()} onCancel={() => setPartWarn(null)} />}
    {editService && <EditServiceDialog service={editService} workers={jobWorkers.rows}
      onClose={() => setEditService(null)} onSaved={reloadDetail} />}
    {deleteLine && <ConfirmDialog title={T("حذف السطر؟")} danger
      body={T('سيُحذف «{0}» من بطاقة المهمة.', deleteLine.row.description ?? deleteLine.row.name)}
      confirmLabel={T("حذف")} cancelLabel={T("إلغاء")}
      onConfirm={async () => {
        try {
          await client.call('delete_work_order_line', [deleteLine.kind, deleteLine.row.id]);
          setDeleteLine(null); toast(T('حُذف السطر'), 'ok'); reloadDetail();
        } catch (e: any) { toast(String(e?.message ?? e), 'err'); }
      }}
      onCancel={() => setDeleteLine(null)} />}
    {printing === 'invoice' && job && inv && (
      <PrintPreview title={T('فاتورة {0}/{1}', inv.year, inv.number ?? T('مسودة'))}
        onClose={() => setPrinting(false)}
        printTitle={T('فاتورة {0}-{1}', inv.year, inv.number ?? T('مسودة'))}>
        <InvoiceSheet workshop={workshopName} logo={settings.rows[0]?.logo_data}
          contact={[settings.rows[0]?.rc ? `RC ${settings.rows[0].rc}` : '',
            settings.rows[0]?.nif ? `NIF ${settings.rows[0].nif}` : '',
            settings.rows[0]?.nis ? `NIS ${settings.rows[0].nis}` : ''].filter(Boolean).join(' · ')}
          number={inv.number ? `${inv.year}/${inv.number}` : T('مسودة')}
          date={inv.issued_at ? fmtTime(inv.issued_at) : fmtTime(job.created_at)}
          customer={cust?.name ?? job.customer_name}
          customerDetail={[cust?.phone, cust?.email].filter(Boolean).join(' · ')}
          vehicle={veh ? `${veh.make} ${veh.model}` : `${job.make} ${job.model}`}
          vehicleDetail={`Matricule ${veh?.plate ?? job.plate}${veh?.vin ? ` · VIN ${veh.vin}` : ''}`}
          lines={[
            ...services.map(sv => ({ description: sv.description, kind: T('خدمة'),
              qty: Number(sv.quantity), unitPrice: Number(sv.customer_price),
              tvaRate: inv.with_tva ? Number(settings.rows[0]?.tva_services ?? 9) : 0,
              amount: Number(sv.customer_price) * Number(sv.quantity) })),
            ...parts.filter(pt => pt.install_status === 'installed').map(pt => ({
              description: pt.description ?? pt.name, kind: T('قطعة مركبة'),
              qty: Number(pt.quantity), unitPrice: Number(pt.unit_price),
              tvaRate: inv.with_tva ? Number(settings.rows[0]?.tva_goods ?? 19) : 0,
              amount: Number(pt.unit_price) * Number(pt.quantity) })),
          ]}
          totalHt={Number(inv.total_ht)} tvaServices={Number(inv.tva_services_amount)}
          tvaGoods={Number(inv.tva_goods_amount)} totalTtc={Number(inv.total_ttc)}
          paid={Number(inv.paid)} remaining={Number(inv.remaining)} />
      </PrintPreview>
    )}
  </>;
}

/* ---------------- Customers & vehicles ---------------- */
export function Customers() {
  const toast = useToast();
  const { rows, reload } = useView('customer_balances');
  const vehicles = useView('vehicles');
  const [tab, setTab] = useState<'clients' | 'vehicles'>('clients');
  const [open, setOpen] = useState(false);
  const [vehicleFor, setVehicleFor] = useState<string | null>(null);
  const [form, setForm] = useState({ name: '', phone: '', email: '', type: 'walk_in' });
  const [photo, setPhoto] = useState<PickedPhoto[]>([]);
  const [hideWalkIns, setHideWalkIns] = useState(false);
  const [selVehicle, setSelVehicle] = useState<string | null>(null);
  const [selCustomer, setSelCustomer] = useState<string | null>(null);
  const [editCustomer, setEditCustomer] = useState<Row | null>(null);
  const [custForm, setCustForm] = useState({ name: '', phone: '', email: '', type: 'walk_in' });
  const [editVehicle, setEditVehicle] = useState<Row | null>(null);
  const [vehForm, setVehForm] = useState(
    { owner: '', make: '', model: '', plate: '', year: '', vin: '', color: '' });
  const openEditCustomer = (r: Row) => {
    if (isDefaultCustomer(r)) { toast(T('الافتراضي لا يُعدَّل'), 'err'); return; }
    setSelCustomer(r.id); setEditCustomer(r);
    setCustForm({ name: r.name ?? '', phone: r.phone ?? '', email: r.email ?? '',
      type: r.customer_type ?? 'walk_in' });
  };
  const openEditVehicle = (r: Row) => {
    if (isDefaultVehicle(r)) { toast(T('الافتراضي لا يُعدَّل'), 'err'); return; }
    setSelVehicle(r.id); setEditVehicle(r);
    setVehForm({ owner: r.customer_id ?? '', make: r.make ?? '', model: r.model ?? '',
      plate: r.plate ?? '', year: r.year != null ? String(r.year) : '',
      vin: r.vin ?? '', color: r.color ?? '' });
  };
  const [photoCounts, setPhotoCounts] = useState<Record<string, number>>({});
  const loadPhotoCounts = useCallback(async () => {
    try {
      const all = await client.view('vehicle_photos');
      const counts: Record<string, number> = {};
      for (const r of all) counts[r.vehicle_id] = (counts[r.vehicle_id] ?? 0) + 1;
      setPhotoCounts(counts);
    } catch { setPhotoCounts({}); }
  }, []);
  useEffect(() => { void loadPhotoCounts(); }, [loadPhotoCounts, vehicles.rows.length]);
  const walkInCount = rows.filter(r => !isDefaultCustomer(r)
    && (r.customer_type ?? 'walk_in') === 'walk_in').length;
  const visibleRows = defaultsFirst(hideWalkIns
    ? rows.filter(r => isDefaultCustomer(r)
        || (r.customer_type ?? 'walk_in') !== 'walk_in') : rows, isDefaultCustomer);
  const vehicleRows = defaultsFirst(vehicles.rows, isDefaultVehicle);
  const defaultCustomer = rows.find(isDefaultCustomer);
  const refresh = () => { void reload(); void vehicles.reload(); void loadPhotoCounts(); };
  return <Page buttons={[
      { color: '#3B82F6', title: T('الزبائن'), icon: 'users', active: tab === 'clients',
        badge: rows.length, callback: () => setTab('clients') },
      { color: '#F59E0B', title: T('السيارات'), icon: 'car', active: tab === 'vehicles',
        badge: vehicles.rows.length, callback: () => setTab('vehicles') },
      { separator: true },
      ...(tab === 'clients' ? [
        { color: '#3B82F6', title: T('زبون جديد'), icon: 'plus', callback: () => setOpen(true) },
        { color: '#16A34A', title: T('تعديل الزبون'), icon: 'pencil',
          disabled: !selCustomer || isDefaultCustomer(rows.find(r => r.id === selCustomer) ?? ({} as Row)),
          callback: () => { const r = rows.find(x => x.id === selCustomer); if (r) openEditCustomer(r); } },
        { color: '#F59E0B', title: hideWalkIns ? T('إظهار العابرين') : T('إخفاء العابرين'),
          icon: 'eye', active: hideWalkIns, badge: walkInCount,
          callback: () => setHideWalkIns(h => !h) },
      ] : [
        { color: '#F59E0B', title: T('سيارة جديدة'), icon: 'plus', hot: true,
          callback: () => setVehicleFor(defaultCustomer?.id ?? rows[0]?.id ?? '') },
        { color: '#16A34A', title: T('تعديل السيارة'), icon: 'pencil',
          disabled: !selVehicle || isDefaultVehicle(vehicles.rows.find(r => r.id === selVehicle) ?? ({} as Row)),
          callback: () => { const r = vehicles.rows.find(x => x.id === selVehicle); if (r) openEditVehicle(r); } },
      ]),
      { color: '#0EA5E9', title: T('تحديث'), icon: 'refresh', callback: refresh },
    ]}
    info={tab === 'clients'
      ? <InfoChip>{T('الزبائن')}: {visibleRows.length}</InfoChip>
      : <InfoChip>{T('السيارات')}: {vehicles.rows.length}</InfoChip>}
    infoRight={tab === 'clients'
      ? <InfoChip>Σ {T('الدين')}: <Money value={rows.reduce((sum, r) => sum + Number(r.debt ?? 0), 0)} /></InfoChip>
      : <InfoChip>{T('صور السيارة')}: {Object.values(photoCounts).reduce((a, b) => a + b, 0)}</InfoChip>}>
    {tab === 'clients' ? <>
    <DataTable emptyText={hideWalkIns ? T('لا زبائن دائمين بعد') : T('لا زبائن بعد')}
      rows={visibleRows} searchable paginable pageSize={15} selectable
      selectedId={selCustomer} onSelect={r => setSelCustomer(r.id)}
      onRowDoubleClick={openEditCustomer} columns={[
      { key: 'name', header: T('الزبون'), render: r => (
        <span className="gm-actions">
          <Avatar name={displayCustomerName(r.name)} photo={r.photo_path} />
          <b>{displayCustomerName(r.name)}</b>
          {isDefaultCustomer(r) && <Badge tone="info">{T('افتراضي')}</Badge>}
        </span>) },
      { key: 'type', header: T('النوع'), render: r =>
          <StatusBadge status={r.customer_type ?? 'walk_in'} label={st(r.customer_type ?? 'walk_in')} /> },
      { key: 'phone', header: T('الهاتف'), render: r => r.phone ?? '—' },
      { key: 'email', header: 'Email', render: r => r.email ?? '—' },
      { key: 'debt', header: T('الدين'), numeric: true, render: r => <TintedMoney tone="rest" value={Number(r.debt)} /> },
      { key: 'act', header: '', render: r => isDefaultCustomer(r)
          ? <span className="gm-muted">{T('لا يُحذف')}</span>
          : <Button size="sm" onClick={() => setVehicleFor(r.id)} icon="plus">{T("سيارة")}</Button> },
    ]} />
    </> : <>
    <DataTable emptyText={T("لا سيارات بعد")} rows={vehicleRows}
      searchable paginable pageSize={15} selectable
      selectedId={selVehicle} onSelect={r => setSelVehicle(r.id)}
      onRowDoubleClick={openEditVehicle} columns={[
      { key: 'car', header: T('السيارة'), render: r => (
        <span className="gm-actions"><b>{vehicleLabel(r)}</b>
          {isDefaultVehicle(r) && <Badge tone="info">{T('افتراضي')}</Badge>}</span>) },
      { key: 'plate', header: 'Matricule', render: r => r.plate },
      { key: 'year', header: T('السنة'), numeric: true, render: r => r.year ?? '—' },
      { key: 'color', header: T('اللون'), render: r => r.color ?? '—' },
      { key: 'vin', header: 'VIN', render: r => r.vin ?? '—' },
      { key: 'owner', header: T('الزبون'),
        render: r => displayCustomerName(r.customer_name) || '—' },
      { key: 'photos', header: T('صور السيارة'), numeric: true,
        render: r => photoCounts[r.id] ?? 0 },
    ]} />
    <VehiclePhotos vehicleId={selVehicle ?? vehicleRows[0]?.id} />
    </>}
    {open && <Modal title={T("زبون جديد")} onClose={() => setOpen(false)}
      actions={<><Button onClick={() => setOpen(false)} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={async () => {
          if (!form.name.trim()) { toast(T('اسم الزبون مطلوب'), 'err'); return; }
          try {
            const photoPath = photo.length ? await storePhoto(photo[0]) : null;
            const id = await client.call('upsert_customer',
              [null, form.name.trim(), form.phone.trim() || null, null, null,
               form.type, form.email.trim() || null, photoPath]);
            if (photo.length)
              await client.call('register_attachment',
                ['customer', id, photoPath, await sha256Hex(photo[0].file),
                 photo[0].file.type || null, photo[0].file.size, null]);
            setOpen(false); setPhoto([]);
            setForm({ name: '', phone: '', email: '', type: 'walk_in' });
            toast(T('أُضيف الزبون'), 'ok'); await reload();
          } catch (e: any) { toast(errMsg(e), 'err'); }
        }} icon="check">{T("حفظ")}</Button></>}>
      <FormGrid>
        <TextField label={T("الاسم")} value={form.name}
          onChange={e => setForm({ ...form, name: e.target.value })} />
        <SelectField label={T("النوع")} value={form.type}
          onChange={e => setForm({ ...form, type: e.target.value })}
          options={[{ value: 'regular', label: T('دائم') }, { value: 'walk_in', label: T('عابر') }]} />
        <TextField label={T("الهاتف")} value={form.phone}
          onChange={e => setForm({ ...form, phone: e.target.value })} />
        <TextField label="Email" type="email" value={form.email}
          onChange={e => setForm({ ...form, email: e.target.value })} />
      </FormGrid>
      <PhotoGallery label={T("صورة الزبون")} photos={photo}
        onChange={p => setPhoto(p.slice(-1))} />
    </Modal>}
    {editCustomer && <Modal title={T('تعديل الزبون')} onClose={() => setEditCustomer(null)}
      actions={<><Button onClick={() => setEditCustomer(null)} icon="x">{T('إلغاء')}</Button>
        <Button variant="gold" icon="check" onClick={async () => {
          if (!custForm.name.trim()) { toast(T('اسم الزبون مطلوب'), 'err'); return; }
          try {
            await client.call('upsert_customer',
              [editCustomer.id, custForm.name.trim(), custForm.phone.trim() || null,
               null, null, custForm.type, custForm.email.trim() || null,
               editCustomer.photo_path ?? null]);
            setEditCustomer(null); toast(T('عُدّلت بيانات الزبون'), 'ok'); await reload();
          } catch (e: any) { toast(errMsg(e), 'err'); }
        }}>{T('حفظ')}</Button></>}>
      <FormGrid>
        <TextField label={T('الاسم')} value={custForm.name}
          onChange={e => setCustForm({ ...custForm, name: e.target.value })} />
        <SelectField label={T('النوع')} value={custForm.type}
          onChange={e => setCustForm({ ...custForm, type: e.target.value })}
          options={[{ value: 'regular', label: T('دائم') }, { value: 'walk_in', label: T('عابر') }]} />
        <TextField label={T('الهاتف')} value={custForm.phone}
          onChange={e => setCustForm({ ...custForm, phone: e.target.value })} />
        <TextField label="Email" type="email" value={custForm.email}
          onChange={e => setCustForm({ ...custForm, email: e.target.value })} />
      </FormGrid>
    </Modal>}
    {editVehicle && <Modal title={T('تعديل السيارة')} onClose={() => setEditVehicle(null)}
      actions={<><Button onClick={() => setEditVehicle(null)} icon="x">{T('إلغاء')}</Button>
        <Button variant="gold" icon="check" onClick={async () => {
          if (!vehForm.plate.trim()) { toast(T('matricule مطلوب'), 'err'); return; }
          const year = vehForm.year.trim() ? Number(vehForm.year) : null;
          if (year !== null && (!Number.isInteger(year) || year < 1950 || year > 2100)) {
            toast(T('سنة السيارة يجب أن تكون بين 1950 و2100'), 'err'); return;
          }
          try {
            await client.call('upsert_vehicle',
              [editVehicle.id, vehForm.owner || editVehicle.customer_id,
               vehForm.make.trim(), vehForm.model.trim(), vehForm.plate.trim(),
               year, vehForm.vin.trim() || null, null, vehForm.color.trim() || null]);
            setEditVehicle(null); toast(T('عُدّلت بيانات السيارة'), 'ok');
            await vehicles.reload();
          } catch (e: any) { toast(errMsg(e), 'err'); }
        }}>{T('حفظ')}</Button></>}>
      <FormGrid>
        <SelectField label={T('الزبون')} value={vehForm.owner}
          onChange={e => setVehForm({ ...vehForm, owner: e.target.value })}
          options={defaultsFirst(rows, isDefaultCustomer)
            .map(c => ({ value: c.id, label: displayCustomerName(c.name) }))} />
        <TextField label={T('الصنع')} value={vehForm.make}
          onChange={e => setVehForm({ ...vehForm, make: e.target.value })} />
        <TextField label={T('الموديل')} value={vehForm.model}
          onChange={e => setVehForm({ ...vehForm, model: e.target.value })} />
        <TextField label="Matricule" value={vehForm.plate}
          onChange={e => setVehForm({ ...vehForm, plate: e.target.value })} />
        <NumberField label={T('السنة')} value={vehForm.year}
          onChange={e => setVehForm({ ...vehForm, year: e.target.value })} />
        <TextField label="VIN" value={vehForm.vin}
          onChange={e => setVehForm({ ...vehForm, vin: e.target.value })} />
        <TextField label={T('اللون')} value={vehForm.color}
          onChange={e => setVehForm({ ...vehForm, color: e.target.value })} />
      </FormGrid>
    </Modal>}
    {vehicleFor !== null && <AddVehicleModal customerId={vehicleFor}
      customers={defaultsFirst(rows, isDefaultCustomer)}
      onClose={() => setVehicleFor(null)}
      onCreated={async () => { setVehicleFor(null); await vehicles.reload(); }} />}
  </Page>;
}

/* ---------------- Stock / purchases / sales ---------------- */
export function Stock() {
  const toast = useToast();
  const { rows: allRows, reload } = useView('stock');
  const [onlyLow, setOnlyLow] = useState(
    () => takeNavPreset('gm-stock-low') === '1');
  const rows = onlyLow
    ? allRows.filter(r => r.is_low || r.is_negative) : allRows;
  const [partOpen, setPartOpen] = useState(false);
  const [serviceOpen, setServiceOpen] = useState(false);
  const [partForm, setPartForm] = useState({ name: '', sku: '', cost: '', price: '' });
  const [serviceForm, setServiceForm] = useState({ name: '', price: '' });
  const [selPart, setSelPart] = useState<string | null>(null);
  const [editPart, setEditPart] = useState<Row | null>(null);
  const [editForm, setEditForm] = useState(
    { name: '', sku: '', cost: '', price: '', delta: '0', reason: '' });
  const openEditPart = (r: Row) => {
    setSelPart(r.id); setEditPart(r);
    setEditForm({ name: r.name ?? '', sku: r.sku ?? '',
      cost: String(r.unit_cost ?? ''), price: String(r.sale_price ?? ''),
      delta: '0', reason: '' });
  };
  return <Page buttons={[
      { color: '#3B82F6', title: T('قطعة جديدة'), icon: 'package', callback: () => setPartOpen(true) },
      { color: '#16A34A', title: T('تعديل القطعة'), icon: 'pencil', disabled: !selPart,
        callback: () => { const r = rows.find(x => x.id === selPart); if (r) openEditPart(r); } },
      { color: '#F59E0B', title: T('خدمة جديدة'), icon: 'wrench', hot: true, callback: () => setServiceOpen(true) },
      { color: '#0EA5E9', title: T('تحديث'), icon: 'refresh', callback: () => void reload() },
    ]}
    info={<InfoChip>Σ {T('قيمة المخزون')}: <Money value={allRows.reduce((sum, r) => sum + Number(r.stock_value ?? 0), 0)} /></InfoChip>}
    infoRight={<InfoChip>{T('منخفضة/سالبة')}: {allRows.filter(r => r.is_low || r.is_negative).length} / {allRows.length}</InfoChip>}>
    {onlyLow && <div className="gm-mb">
      <Badge tone="wait">{T('عرض القطع المنخفضة/السالبة فقط')}</Badge>{' '}
      <Button size="sm" variant="ghost" onClick={() => setOnlyLow(false)}>
        {T('عرض كل القطع')}</Button>
    </div>}
    <DataTable emptyText={T("لا قطع بعد")} rows={rows} searchable paginable pageSize={25} selectable
      selectedId={selPart} onSelect={r => setSelPart(r.id)}
      onRowDoubleClick={openEditPart} columns={[
      { key: 'name', header: T('القطعة'), render: r => <b>{r.name}</b> },
      { key: 'sku', header: 'SKU', render: r => r.sku ?? '—' },
      { key: 'balance', header: T('الرصيد'), numeric: true,
        render: r => <span className={r.is_negative ? 'gm-money gm-money--neg' : undefined}>{r.balance}</span> },
      { key: 'cost', header: T('التكلفة'), numeric: true, render: r => <Money value={Number(r.unit_cost)} /> },
      { key: 'price', header: T('سعر البيع HT'), numeric: true, render: r => <Money value={Number(r.sale_price)} /> },
      { key: 'value', header: T('قيمة المخزون'), numeric: true, render: r => <TintedMoney tone="net" value={Number(r.stock_value)} /> },
      { key: 'state', header: T('الحالة'), render: r => r.is_negative
          ? <Badge tone="urgent">{T("سالب")}</Badge> : r.is_low ? <Badge tone="wait">{T("منخفض")}</Badge> : <Badge tone="ok">{T("متوفر")}</Badge> },
    ]} />
    {partOpen && <Modal title={T('قطعة جديدة')} onClose={() => setPartOpen(false)}
      actions={<><Button onClick={() => setPartOpen(false)} icon="x">{T('إلغاء')}</Button>
        <Button variant="gold" icon="check" onClick={async () => {
          if (!partForm.name.trim()) { toast(T('اسم القطعة مطلوب'), 'err'); return; }
          if (!saleAboveCost(Number(partForm.price) || 0, Number(partForm.cost) || 0)) {
            toast(PRICE_RULE_MSG(), 'err'); return;
          }
          try {
            await client.call('upsert_product', [null, partForm.name.trim(),
              partForm.sku.trim() || null, Number(partForm.cost) || 0,
              Number(partForm.price) || 0, 0]);
            setPartOpen(false); setPartForm({ name: '', sku: '', cost: '', price: '' });
            toast(T('أُضيفت القطعة'), 'ok'); await reload();
          } catch (e: any) { toast(errMsg(e), 'err'); }
        }}>{T('حفظ')}</Button></>}>
      <FormGrid>
        <TextField label={T('اسم القطعة')} value={partForm.name}
          onChange={e => setPartForm({ ...partForm, name: e.target.value })} />
        <TextField label="SKU" value={partForm.sku}
          onChange={e => setPartForm({ ...partForm, sku: e.target.value })} />
        <NumberField label={T('سعر الشراء')} value={partForm.cost}
          onChange={e => setPartForm({ ...partForm, cost: e.target.value })} />
        <NumberField label={T('ثمن البيع للزبون HT')} value={partForm.price}
          onChange={e => setPartForm({ ...partForm, price: e.target.value })} />
      </FormGrid>
    </Modal>}
    {editPart && <Modal title={T('تعديل القطعة')} onClose={() => setEditPart(null)}
      actions={<><Button onClick={() => setEditPart(null)} icon="x">{T('إلغاء')}</Button>
        <Button variant="gold" icon="check" onClick={async () => {
          if (!editForm.name.trim()) { toast(T('اسم القطعة مطلوب'), 'err'); return; }
          const cost = Number(editForm.cost) || 0, price = Number(editForm.price) || 0;
          if (!saleAboveCost(price, cost)) { toast(PRICE_RULE_MSG(), 'err'); return; }
          const delta = Number(editForm.delta) || 0;
          if (delta !== 0 && !editForm.reason.trim()) {
            toast(T('سبب تعديل المخزون مطلوب'), 'err'); return;
          }
          try {
            await client.call('update_product',
              [editPart.id, editForm.name.trim(), editForm.sku.trim() || null,
               cost, price, delta, editForm.reason.trim() || null]);
            setEditPart(null); toast(T('عُدّلت القطعة'), 'ok'); await reload();
          } catch (e: any) {
            toast(errMsg(e).includes('GM_PRICE_ORDER') ? PRICE_RULE_MSG() : errMsg(e), 'err');
          }
        }}>{T('حفظ')}</Button></>}>
      <FormGrid>
        <TextField label={T('اسم القطعة')} value={editForm.name}
          onChange={e => setEditForm({ ...editForm, name: e.target.value })} />
        <TextField label={T('المرجع')} value={editForm.sku}
          onChange={e => setEditForm({ ...editForm, sku: e.target.value })} />
        <NumberField label={T('سعر الشراء')} value={editForm.cost}
          onChange={e => setEditForm({ ...editForm, cost: e.target.value })} />
        <NumberField label={T('ثمن البيع للزبون HT')} value={editForm.price}
          onChange={e => setEditForm({ ...editForm, price: e.target.value })} />
        <NumberField label={T('تعديل المخزون (+/-)')} value={editForm.delta}
          hint={T('الرصيد الحالي: {0} — الكمية تتغير بحركة مخزون فقط', editPart.balance ?? 0)}
          onChange={e => setEditForm({ ...editForm, delta: e.target.value })} />
        <TextField label={T('سبب التعديل')} value={editForm.reason}
          onChange={e => setEditForm({ ...editForm, reason: e.target.value })} />
      </FormGrid>
    </Modal>}
    {serviceOpen && <Modal title={T('خدمة جديدة')} onClose={() => setServiceOpen(false)}
      actions={<><Button onClick={() => setServiceOpen(false)} icon="x">{T('إلغاء')}</Button>
        <Button variant="gold" icon="check" onClick={async () => {
          if (!serviceForm.name.trim() || !(Number(serviceForm.price) >= 0)) {
            toast(T('وصف الخدمة وسعرها للزبون مطلوبان'), 'err'); return;
          }
          try {
            await client.call('upsert_service',
              [null, serviceForm.name.trim(), null, Number(serviceForm.price)]);
            setServiceOpen(false); setServiceForm({ name: '', price: '' });
            toast(T('أُضيفت الخدمة بسعرها'), 'ok');
          } catch (e: any) { toast(errMsg(e), 'err'); }
        }}>{T('حفظ')}</Button></>}>
      <FormGrid>
        <TextField label={T('الخدمة')} value={serviceForm.name}
          onChange={e => setServiceForm({ ...serviceForm, name: e.target.value })} />
        <NumberField label={T('سعر الخدمة')} value={serviceForm.price}
          onChange={e => setServiceForm({ ...serviceForm, price: e.target.value })} />
      </FormGrid>
    </Modal>}
  </Page>;
}

export function PurchasesSales() {
  const toast = useToast();
  const [tab, setTab] = useState<'purchases' | 'sales'>('purchases');
  const stock = useView('stock');
  const suppliers = useView('suppliers');
  const customers = useView('customer_balances');
  const purchases = useView('purchases');
  const sales = useView('sales');
  const settings = useView('settings');
  const [invoicePurchase, setInvoicePurchase] = useState<Row | null>(null);
  const [purchaseItems, setPurchaseItems] = useState<Row[]>([]);
  const [invoiceSale, setInvoiceSale] = useState<Row | null>(null);
  const [saleItems, setSaleItems] = useState<Row[]>([]);
  const openSaleInvoice = async (row: Row) => {
    setInvoiceSale(row); setSaleItems([]);
    try {
      const items = await client.view('sale_items');
      setSaleItems(items.filter((i: Row) => i.sale_id === row.id));
    } catch { /* no ui.sale_items view yet: summary line fallback */ }
  };
  const openPurchaseInvoice = async (row: Row) => {
    setInvoicePurchase(row); setPurchaseItems([]);
    try {
      const items = await client.view('purchase_items');
      setPurchaseItems(items.filter((i: Row) => i.purchase_id === row.id));
    } catch { /* no ui.purchase_items view yet: summary line fallback */ }
  };
  const [party, setParty] = useState('');
  const [lines, setLines] = useState<{ product: string; qty: string; price: string; salePrice: string }[]>(
    [{ product: '', qty: '1', price: '', salePrice: '' }]);
  const [warn, setWarn] = useState<string | null>(null);
  const [addSupplier, setAddSupplier] = useState(false);
  const [supplierForm, setSupplierForm] = useState({ name: '', phone: '' });
  const [addProductFor, setAddProductFor] = useState<number | null>(null);
  const [formOpen, setFormOpen] = useState(false);
  const [editing, setEditing] = useState<Row | null>(null);
  const [notes, setNotes] = useState('');
  const [selPurchase, setSelPurchase] = useState<string | null>(null);
  const [selSale, setSelSale] = useState<string | null>(null);
  // Parts created from this form, merged into the dropdown immediately so a
  // new part is selectable even before the stock view reload lands.
  const [extraProducts, setExtraProducts] = useState<Row[]>([]);
  const productRows = [...stock.rows,
    ...extraProducts.filter(e => !stock.rows.some(r => r.id === e.id))];
  const openCreate = () => { setEditing(null); setParty(isPurchase ? '' :
    (customers.rows.find(isDefaultCustomer)?.id ?? ''));
    setLines([{ product: '', qty: '1', price: '', salePrice: '' }]);
    setNotes(''); setFormOpen(true); };
  const openEdit = async (row: Row) => {
    setEditing(row); setNotes(row.notes ?? '');
    setParty(isPurchase ? (row.supplier_id ?? '') : (row.customer_id ?? ''));
    let items: Row[] = [];
    try {
      const all = await client.view(isPurchase ? 'purchase_items' : 'sale_items');
      items = all.filter((i: Row) =>
        (isPurchase ? i.purchase_id : i.sale_id) === row.id);
    } catch { /* no items view: start with one empty line */ }
    setLines(items.length > 0 ? items.map(i => ({
      product: i.product_id, qty: String(i.quantity),
      price: String(isPurchase ? i.unit_cost : i.unit_price),
      salePrice: '' })) : [{ product: '', qty: '1', price: '', salePrice: '' }]);
    setFormOpen(true);
  };
  const [productForm, setProductForm] = useState(
    { name: '', sku: '', purchasePrice: '', salePrice: '' });
  const isPurchase = tab === 'purchases';
  const partyRows = isPurchase ? suppliers.rows : customers.rows;
  const setLine = (i: number, patch: Partial<typeof lines[number]>) =>
    setLines(ls => ls.map((l, j) => j === i ? { ...l, ...patch } : l));
  const total = lines.reduce((sum, l) => sum + (Number(l.qty) || 0) * (Number(l.price) || 0), 0);
  const submit = async (confirmNegative: boolean) => {
    if (lines.length === 0 || lines.some(l => !l.product)) {
      toast(T('أضف سطرًا واحدًا على الأقل بقطعة وكمية'), 'err'); return;
    }
    if (lines.some(l => !(Number(l.qty) > 0))) {
      toast(T('الكمية يجب أن تكون أكبر من صفر'), 'err'); return;
    }
    if (isPurchase && lines.some(l => l.price.trim() === '' || !(Number(l.price) > 0))) {
      toast(T('سعر الشراء مطلوب ويجب أن يكون أكبر من صفر'), 'err'); return;
    }
    if (!isPurchase && lines.some(l => l.price.trim() === '' || !(Number(l.price) >= 0))) {
      toast(T('ثمن البيع مطلوب ولا يكون سالبًا'), 'err'); return;
    }
    if (isPurchase && lines.some(l => l.salePrice.trim() !== '' && !(Number(l.salePrice) >= 0))) {
      toast(T('ثمن البيع مطلوب ولا يكون سالبًا'), 'err'); return;
    }
    if (isPurchase && lines.some(l => l.salePrice.trim() !== ''
        && !saleAboveCost(Number(l.salePrice), Number(l.price)))) {
      toast(PRICE_RULE_MSG(), 'err'); return;
    }
    if (!isPurchase && lines.some(l => !saleAboveCost(Number(l.price),
        Number(productRows.find(r => r.id === l.product)?.unit_cost ?? 0)))) {
      toast(PRICE_RULE_MSG(), 'err'); return;
    }
    const items = lines.map(l => isPurchase
      ? { product_id: l.product, quantity: Number(l.qty), unit_cost: Number(l.price),
          ...(l.salePrice.trim() ? { sale_price: Number(l.salePrice) } : {}) }
      : { product_id: l.product, quantity: Number(l.qty), unit_price: Number(l.price) });
    if (isPurchase && !party) { toast(T('اختر المورد'), 'err'); return; }
    try {
      const r = editing
        ? (isPurchase
          ? await client.call('update_purchase', [editing.id, party, items, notes.trim() || null])
          : await client.call('update_sale', [editing.id, party || null, items, notes.trim() || null]))
        : isPurchase
          ? await client.call('record_purchase', [party, items])
          : await client.call('record_sale', [party || null, items, confirmNegative]);
      setWarn(null);
      toast(editing ? T('حُدّثت الفاتورة')
        : isPurchase
        ? T('سُجّل الشراء رقم {0} بمجموع {1} دج', r.number, Number(r.total).toLocaleString('fr-DZ'))
        : T('سُجّل البيع رقم {0} بمجموع {1} دج HT', r.number, Number(r.total).toLocaleString('fr-DZ')), 'ok');
      setLines([{ product: '', qty: '1', price: '', salePrice: '' }]);
      setFormOpen(false); setEditing(null);
      await Promise.all([stock.reload(), purchases.reload(), sales.reload()]);
    } catch (e: any) {
      const msg = errMsg(e);
      if (msg.includes('GM_STOCK_NEGATIVE') && !confirmNegative) setWarn(msg);
      else toast(msg, 'err');
    }
  };
  const switchTab = (t: 'purchases' | 'sales') => { setTab(t);
    setParty(t === 'sales' ? (customers.rows.find(isDefaultCustomer)?.id ?? '') : ''); };
  const selRow = isPurchase
    ? purchases.rows.find(r => r.id === selPurchase)
    : sales.rows.find(r => r.id === selSale);
  return <Page buttons={[
      { color: '#EF4444', title: T('المشتريات'), icon: 'cart', active: isPurchase,
        badge: purchases.rows.length, callback: () => switchTab('purchases') },
      { color: '#F59E0B', title: T('البيع المباشر'), icon: 'banknote', active: !isPurchase,
        badge: sales.rows.length, callback: () => switchTab('sales') },
      { separator: true },
      { color: '#3B82F6', title: isPurchase ? T('شراء جديد') : T('بيع جديد'),
        icon: 'plus', callback: openCreate },
      { color: '#64748B', title: T('تعديل'), icon: 'pencil', disabled: !selRow,
        callback: () => { if (selRow) void openEdit(selRow); } },
      { color: '#374151', title: T('طباعة'), icon: 'printer',
        disabled: !selRow,
        callback: () => { if (!selRow) return;
          if (isPurchase) void openPurchaseInvoice(selRow);
          else void openSaleInvoice(selRow); } },
    ]}
    info={<InfoChip>Σ <Money value={(isPurchase ? purchases.rows : sales.rows)
      .reduce((sum, r) => sum + Number(r.total ?? 0), 0)} /></InfoChip>}
    infoRight={<InfoChip>{T('التحديد')}: {selRow ? 1 : 0} / {(isPurchase ? purchases.rows : sales.rows).length}</InfoChip>}>
    {formOpen && <Modal wide
      title={editing ? (isPurchase ? T('تعديل فاتورة الشراء') : T('تعديل فاتورة البيع'))
        : (isPurchase ? T('شراء جديد') : T('بيع مباشر جديد'))}
      onClose={() => setFormOpen(false)}
      actions={<Button onClick={() => setFormOpen(false)} icon="x">{T("إغلاق")}</Button>}>
      <FormGrid>
        {isPurchase ? (
          <SelectAddField label={T("المورد")} value={party}
            addLabel={T("إضافة مورد جديد")} onAdd={() => setAddSupplier(true)}
            onChange={e => setParty(e.target.value)}
            options={[{ value: '', label: T('— اختر المورد —') },
              ...partyRows.map(r => ({ value: r.id, label: r.name }))]} />
        ) : (
          <SelectField label={T("الزبون (اختياري)")} value={party}
            onChange={e => setParty(e.target.value)}
            options={[{ value: '', label: T('— بلا زبون —') },
              ...defaultsFirst(partyRows, isDefaultCustomer).map(r => ({ value: r.id,
                label: customerOptionLabel(r) }))]} />
        )}
      </FormGrid>
      {lines.map((l, i) => (
        <FormGrid key={i}>
          <SelectAddField label={T('القطعة {0}', i + 1)} value={l.product}
            addLabel={T("إضافة قطعة جديدة")} onAdd={() => setAddProductFor(i)}
            onChange={e => {
              const prod = productRows.find(r => r.id === e.target.value);
              setLine(i, { product: e.target.value,
                price: prod ? String(isPurchase ? prod.unit_cost : prod.sale_price) : l.price,
                salePrice: prod ? String(prod.sale_price) : l.salePrice });
            }}
            options={[{ value: '', label: T('— اختر القطعة —') },
              ...productRows.map(r => ({ value: r.id, label: T('{0} (الرصيد {1})', r.name, r.balance) }))]} />
          <NumberField label={T("الكمية")} value={l.qty}
            onChange={e => setLine(i, { qty: e.target.value })} />
          <NumberField label={isPurchase ? T('سعر الشراء للوحدة دج') : T('سعر البيع HT للوحدة دج')}
            value={l.price} onChange={e => setLine(i, { price: e.target.value })} />
          {isPurchase && <NumberField label={T("ثمن البيع للزبون HT")} value={l.salePrice}
            hint={T("يُحدَّث سعر بيع القطعة من هنا")}
            onChange={e => setLine(i, { salePrice: e.target.value })} />}
          <div className="gm-field">
            <label>&nbsp;</label>
            <Button onClick={() => setLines(ls => ls.filter((_, j) => j !== i))}
              disabled={lines.length === 1}>{T("حذف السطر")}</Button>
          </div>
        </FormGrid>
      ))}
      <div className="gm-actions gm-actions--mt">
        <Button onClick={() => setLines(ls => [...ls, { product: '', qty: '1', price: '', salePrice: '' }])}>
          + {T("سطر")}</Button>
        <Button variant="gold" size="lg" onClick={() => void submit(false)}>
          {isPurchase ? T('تسجيل الشراء') : T('تسجيل البيع')}</Button>
        <span>{T("المجموع:")} <Money value={total} /></span>
      </div>
      <FormGrid>
        <TextField label={T("ملاحظات")} value={notes}
          onChange={e => setNotes(e.target.value)} />
      </FormGrid>
    </Modal>}
    <SectionTitle>{isPurchase ? T('آخر المشتريات') : T('آخر المبيعات')}</SectionTitle>
    {isPurchase ? (
      <DataTable emptyText={T("لا مشتريات بعد")} rows={purchases.rows}
        searchable paginable pageSize={15} selectable
        selectedId={selPurchase} onSelect={r => setSelPurchase(r.id)} columns={[
        { key: 'number', header: T('الرقم'), render: r => `${r.year}/${r.number}` },
        { key: 'supplier', header: T('المورد'), render: r => r.supplier_name },
        { key: 'date', header: T('التاريخ'), render: r => String(r.purchased_on).slice(0, 10) },
        { key: 'items', header: T('بنود'), numeric: true, render: r => r.items_count },
        { key: 'total', header: T('المجموع'), numeric: true, render: r => <TintedMoney tone="net" value={Number(r.total)} /> },
      ]} />
    ) : (
      <DataTable emptyText={T("لا مبيعات بعد")} rows={sales.rows}
        searchable paginable pageSize={15} selectable
        selectedId={selSale} onSelect={r => setSelSale(r.id)} columns={[
        { key: 'number', header: T('الرقم'), render: r => `${r.year}/${r.number}` },
        { key: 'customer', header: T('الزبون'), render: r => r.customer_name ?? '—' },
        { key: 'date', header: T('التاريخ'), render: r => String(r.sold_on).slice(0, 10) },
        { key: 'items', header: T('بنود'), numeric: true, render: r => r.items_count },
        { key: 'total', header: T('المجموع HT'), numeric: true, render: r => <TintedMoney tone="net" value={Number(r.total)} /> },
        { key: 'margin', header: T('الهامش'), numeric: true,
          render: r => <TintedMoney tone="paid" value={Number(r.total) - Number(r.total_cost ?? 0)} /> },
      ]} />
    )}
    {invoicePurchase && (() => {
      const sup = suppliers.rows.find(r => r.id === invoicePurchase.supplier_id);
      const lines = purchaseItems.length > 0
        ? purchaseItems.map(i => ({ description: i.product_name ?? i.name ?? '—',
            kind: T('قطعة'), qty: Number(i.quantity),
            unitPrice: Number(i.unit_cost),
            amount: Number(i.quantity) * Number(i.unit_cost) }))
        : [{ description: T('بنود الشراء ({0})', invoicePurchase.items_count ?? 0),
            kind: T('قطعة'), qty: 1, unitPrice: Number(invoicePurchase.total),
            amount: Number(invoicePurchase.total) }];
      const total = lines.reduce((sum, l) => sum + l.amount, 0)
        || Number(invoicePurchase.total);
      return (
      <PrintPreview
        title={T('فاتورة شراء {0}/{1}', invoicePurchase.year, invoicePurchase.number)}
        onClose={() => setInvoicePurchase(null)}
        printTitle={T('فاتورة شراء {0}-{1}', invoicePurchase.year, invoicePurchase.number)}>
        <InvoiceSheet
          workshop={settings.rows[0]?.workshop_name || T('الورشة')}
          logo={settings.rows[0]?.logo_data}
          contact={[settings.rows[0]?.rc ? `RC ${settings.rows[0].rc}` : '',
            settings.rows[0]?.nif ? `NIF ${settings.rows[0].nif}` : '',
            settings.rows[0]?.nis ? `NIS ${settings.rows[0].nis}` : '']
            .filter(Boolean).join(' · ')}
          title={T('فاتورة شراء')} partyLabel={T('المورد')} showPaid={false}
          number={`${invoicePurchase.year}/${invoicePurchase.number}`}
          date={String(invoicePurchase.purchased_on).slice(0, 10)}
          customer={invoicePurchase.supplier_name ?? sup?.name ?? '—'}
          customerDetail={sup?.phone ?? undefined}
          lines={lines} totalHt={total} totalTtc={total} />
      </PrintPreview>);
    })()}
    {invoiceSale && (() => {
      const cust = customers.rows.find(r => r.id === invoiceSale.customer_id);
      const lines = saleItems.length > 0
        ? saleItems.map(i => ({ description: i.product_name ?? i.name ?? '—',
            kind: T('قطعة'), qty: Number(i.quantity),
            unitPrice: Number(i.unit_price),
            amount: Number(i.quantity) * Number(i.unit_price) }))
        : [{ description: T('بنود البيع ({0})', invoiceSale.items_count ?? 0),
            kind: T('قطعة'), qty: 1, unitPrice: Number(invoiceSale.total),
            amount: Number(invoiceSale.total) }];
      const total = lines.reduce((sum, l) => sum + l.amount, 0)
        || Number(invoiceSale.total);
      return (
      <PrintPreview
        title={T('فاتورة بيع {0}/{1}', invoiceSale.year, invoiceSale.number)}
        onClose={() => setInvoiceSale(null)}
        printTitle={T('فاتورة بيع {0}-{1}', invoiceSale.year, invoiceSale.number)}>
        <InvoiceSheet
          workshop={settings.rows[0]?.workshop_name || T('الورشة')}
          logo={settings.rows[0]?.logo_data}
          contact={[settings.rows[0]?.rc ? `RC ${settings.rows[0].rc}` : '',
            settings.rows[0]?.nif ? `NIF ${settings.rows[0].nif}` : '',
            settings.rows[0]?.nis ? `NIS ${settings.rows[0].nis}` : '']
            .filter(Boolean).join(' · ')}
          title={T('فاتورة بيع')} partyLabel={T('الزبون')} showPaid={false}
          number={`${invoiceSale.year}/${invoiceSale.number}`}
          date={String(invoiceSale.sold_on).slice(0, 10)}
          customer={invoiceSale.customer_name ?? cust?.name ?? '—'}
          customerDetail={cust?.phone ?? undefined}
          lines={lines} totalHt={total} totalTtc={total} />
      </PrintPreview>);
    })()}
    {addSupplier && <Modal title={T("مورد جديد")} onClose={() => setAddSupplier(false)}
      actions={<><Button onClick={() => setAddSupplier(false)} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={async () => {
          if (!supplierForm.name.trim()) { toast(T('اسم المورد مطلوب'), 'err'); return; }
          try {
            const id = await client.call('upsert_supplier',
              [null, supplierForm.name.trim(), supplierForm.phone || null, null]);
            await suppliers.reload(); setParty(id);
            setAddSupplier(false); setSupplierForm({ name: '', phone: '' });
            toast(T('أُضيف المورد واختير'), 'ok');
          } catch (e: any) { toast(String(e?.message ?? e), 'err'); }
        }}>{T("حفظ المورد")}</Button></>}>
      <FormGrid>
        <TextField label={T("اسم المورد")} value={supplierForm.name}
          onChange={e => setSupplierForm({ ...supplierForm, name: e.target.value })} />
        <TextField label={T("الهاتف")} value={supplierForm.phone}
          onChange={e => setSupplierForm({ ...supplierForm, phone: e.target.value })} />
      </FormGrid>
    </Modal>}
    {addProductFor !== null && <Modal title={T("قطعة جديدة")} onClose={() => setAddProductFor(null)}
      actions={<><Button onClick={() => setAddProductFor(null)} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={async () => {
          if (!productForm.name.trim()) { toast(T('اسم القطعة مطلوب'), 'err'); return; }
          if (productForm.purchasePrice.trim() === '' || !(Number(productForm.purchasePrice) >= 0)
              || productForm.salePrice.trim() === '' || !(Number(productForm.salePrice) >= 0)) {
            toast(T('سعرا الشراء والبيع مطلوبان ولا يكونان سالبين'), 'err'); return;
          }
          if (!saleAboveCost(Number(productForm.salePrice),
              Number(productForm.purchasePrice))) {
            toast(PRICE_RULE_MSG(), 'err'); return;
          }
          try {
            const id = await client.call('upsert_product',
              [null, productForm.name.trim(), productForm.sku.trim() || null,
               Number(productForm.purchasePrice),
               Number(productForm.salePrice), 0]);
            setExtraProducts(es => [...es, { id, name: productForm.name.trim(),
              balance: 0, unit_cost: Number(productForm.purchasePrice),
              sale_price: Number(productForm.salePrice) }]);
            await stock.reload();
            setLine(addProductFor, { product: id,
              price: isPurchase ? productForm.purchasePrice : productForm.salePrice,
              salePrice: productForm.salePrice });
            setAddProductFor(null);
            setProductForm({ name: '', sku: '', purchasePrice: '', salePrice: '' });
            toast(T('أُضيفت القطعة واختيرت'), 'ok');
          } catch (e: any) { toast(String(e?.message ?? e), 'err'); }
        }}>{T("حفظ القطعة")}</Button></>}>
      <FormGrid>
        <TextField label={T("اسم القطعة")} value={productForm.name}
          onChange={e => setProductForm({ ...productForm, name: e.target.value })} />
        <TextField label={T("SKU (اختياري)")} value={productForm.sku}
          onChange={e => setProductForm({ ...productForm, sku: e.target.value })} />
        <NumberField label={T("سعر الشراء")} value={productForm.purchasePrice}
          onChange={e => setProductForm({ ...productForm, purchasePrice: e.target.value })} />
        <NumberField label={T("ثمن البيع للزبون HT")} value={productForm.salePrice}
          onChange={e => setProductForm({ ...productForm, salePrice: e.target.value })} />
      </FormGrid>
    </Modal>}
    {warn && <WarningConfirmDialog title={T("تحذير: مخزون سالب")} detail={warn}
      confirmLabel={T("البيع رغم السالب")} cancelLabel={T("إلغاء")}
      onConfirm={() => void submit(true)} onCancel={() => setWarn(null)} />}
  </Page>;
}

/* ---------------- Workers ---------------- */
const PAYMENT_METHODS = (): { value: string; label: string }[] => [
  { value: 'cash', label: T('نقدًا') },
  { value: 'transfer', label: T('تحويل') },
  { value: 'cheque', label: T('شيك') },
  { value: 'other', label: T('أخرى') },
];

export function Workers() {
  const toast = useToast();
  const { rows, reload } = useView('worker_today');
  const [tab, setTab] = useState<'today' | 'statement'>('today');
  const [stmt, setStmt] = useState<Row | null>(null);
  const [addOpen, setAddOpen] = useState(false);
  const [workerForm, setWorkerForm] = useState(
    { name: '', phone: '', payType: 'monthly', rate: '', overtime: '' });
  const createdWorkerRef = useRef<{ key: string; id: string } | null>(null);
  const [closeFor, setCloseFor] = useState<Row | null>(null);
  const [attEdit, setAttEdit] = useState<
    { row: Row; date?: string; status: string; checkIn: string;
      checkOut: string } | null>(null);
  // تأكيد إغلاق اليوم يدوياً لكل عامل قبل تجميد لقطته
  const [dayClose, setDayClose] = useState<
    { date: string; rows: Row[]; checked: Set<string> } | null>(null);
  // Manual closing only: opening this page closes nothing. Forgotten days
  // are closed from the confirmation window by picking their date.
  const [closeMonthInput, setCloseMonthInput] = useState(prevMonthStr());
  // كشف العامل (read free, adding operations gated below)
  const [statsFor, setStatsFor] = useState<Row | null>(null);
  const [statsMonth, setStatsMonth] = useState(todayStr().slice(0, 7));
  const [stats, setStats] = useState<any>(null);
  const [moneyForm, setMoneyForm] = useState(
    { kind: 'bonus', amount: '', method: 'cash', date: todayStr(), notes: '' });
  // تعديل معلومات العامل من الكشف (نوع الأجر للقراءة فقط إلا أول مرة)
  const [editForm, setEditForm] = useState(
    { name: '', phone: '', payType: 'monthly', rate: '', overtime: '' });
  const editForRef = useRef<string | null>(null);
  // Selected attendance day + which workers' day is already closed
  // (preview_day_close.already_closed). Closed => inputs disabled until
  // «إعادة افتتاح اليوم» with admin password every time.
  const [attDate, setAttDate] = useState(todayStr());
  const [closedIds, setClosedIds] = useState<Set<string>>(new Set());
  const [reopen, setReopen] = useState<{ pw: string; err: string; busy: boolean } | null>(null);
  const loadDayState = useCallback(async (date: string) => {
    try {
      const preview = await client.call('preview_day_close', [date]);
      const list: Row[] = Array.isArray(preview) ? preview : [];
      setClosedIds(new Set(list.filter(r => r.already_closed)
        .map(r => String(r.worker_id))));
    } catch { setClosedIds(new Set()); }
  }, []);
  useEffect(() => { void loadDayState(attDate); }, [attDate, loadDayState]);
  const dayErr = (e: any) => {
    const m = errMsg(e);
    return m.includes('GM_DAY_CLOSED')
      ? T('اليوم مغلق: أعد افتتاح اليوم بكلمة سر المسؤول قبل التعديل')
      : m.includes('GM_MONTH_CLOSED') ? T('الشهر مغلق: لا يمكن التعديل')
      : m;
  };
  const doReopenDay = async () => {
    if (!reopen || reopen.busy) return;
    setReopen({ ...reopen, busy: true, err: '' });
    try {
      const r = await client.call('reopen_day', [attDate, reopen.pw]);
      setReopen(null);
      toast(T('أُعيد افتتاح اليوم: {0} عامل', r?.workers ?? 0), 'ok');
      await loadDayState(attDate); await reload();
      if (dayClose) await openDayClose(attDate);
    } catch (e: any) {
      const m = errMsg(e);
      setReopen({ ...reopen, busy: false, err:
        m.includes('GM_ADMIN_PASSWORD') ? T('كلمة سر المسؤول خاطئة')
        : m.includes('GM_DAY_NOT_CLOSED') ? T('اليوم غير مغلق')
        : m.includes('GM_MONTH_CLOSED') ? T('الشهر مغلق: لا يمكن إعادة الافتتاح')
        : m });
    }
  };

  /* ---- Admin password gate: critical modifications only, reading is free.
     Unlock lasts 10 minutes in memory; the password itself is never stored. */
  const [unlockedUntil, setUnlockedUntil] = useState(0);
  const [, setLockTick] = useState(0);
  const unlocked = Date.now() < unlockedUntil;
  const pendingRef = useRef<(() => void | Promise<void>) | null>(null);
  const [pwOpen, setPwOpen] = useState(false);
  const [pwSet, setPwSet] = useState<boolean | null>(null);
  const [pw, setPw] = useState('');
  const [pw2, setPw2] = useState('');
  const [pwErr, setPwErr] = useState('');
  const requireAdmin = (action: () => void | Promise<void>) => {
    if (Date.now() < unlockedUntil) { void action(); return; }
    pendingRef.current = action;
    setPw(''); setPw2(''); setPwErr(''); setPwSet(null); setPwOpen(true);
    client.call('admin_password_set', [])
      .then(v => setPwSet(!!v))
      .catch((e: any) => { setPwErr(errMsg(e)); setPwSet(true); });
  };
  const submitPassword = async () => {
    try {
      if (pwSet === false) {
        if (pw.length < 4) { setPwErr(T('كلمة السر قصيرة: 4 أحرف على الأقل')); return; }
        if (pw !== pw2) { setPwErr(T('كلمتا السر غير متطابقتين')); return; }
        await client.call('set_admin_password', [null, pw]);
        toast(T('عُيّنت كلمة سر المسؤول'), 'ok');
      } else {
        const ok = await client.call('verify_admin_password', [pw]);
        if (!ok) { setPwErr(T('كلمة سر المسؤول خاطئة')); return; }
      }
      const until = Date.now() + 10 * 60_000;
      setUnlockedUntil(until);
      setTimeout(() => setLockTick(t => t + 1), 10 * 60_000 + 50);
      setPwOpen(false); setPw(''); setPw2(''); setPwErr('');
      const pending = pendingRef.current; pendingRef.current = null;
      if (pending) void pending();
    } catch (e: any) {
      const msg = errMsg(e);
      setPwErr(msg.includes('GM_ADMIN_PASSWORD_SHORT')
        ? T('كلمة السر قصيرة: 4 أحرف على الأقل')
        : msg.includes('GM_ADMIN_PASSWORD_WRONG')
          ? T('كلمة سر المسؤول خاطئة') : msg);
    }
  };

  const loadStats = useCallback(async () => {
    if (!statsFor) return;
    try {
      setStats(await client.call('worker_month_stats',
        [statsFor.id, `${statsMonth}-01`]));
    } catch (e: any) { toast(errMsg(e), 'err'); setStats(null); }
  }, [statsFor, statsMonth, toast]);
  useEffect(() => { if (statsFor) void loadStats(); }, [statsFor, loadStats]);
  useEffect(() => { editForRef.current = null; }, [statsFor?.id]);
  useEffect(() => {
    if (!stats || editForRef.current === stats.worker_id) return;
    editForRef.current = stats.worker_id;
    setEditForm({
      name: stats.worker_name ?? '',
      phone: stats.phone ?? '',
      payType: stats.pay_type ?? 'monthly',
      rate: stats.pay_rate != null ? String(stats.pay_rate) : '',
      overtime: stats.overtime_coeff != null ? String(stats.overtime_coeff) : '',
    });
  }, [stats]);

  const saveWorkerEdit = async () => {
    if (!statsFor || !stats) return;
    const name = editForm.name.trim();
    // نوع الأجر ثابت بعد تعيينه؛ يُختار مرة واحدة فقط إن لم يوجد أجر بعد
    const payType = stats.pay_type ?? editForm.payType;
    try {
      await client.call('upsert_worker',
        [statsFor.id, name, editForm.phone.trim() || null]);
      await client.call('set_worker_pay_rate',
        [statsFor.id, todayStr(), payType, Number(editForm.rate), 0,
         editForm.overtime.trim() ? Number(editForm.overtime) : null]);
      setStatsFor({ ...statsFor, name });
      toast(T('حُفظت معلومات العامل'), 'ok');
      await loadStats(); await reload();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const requestSaveWorkerEdit = () => {
    if (!editForm.name.trim()) { toast(T('اسم العامل مطلوب'), 'err'); return; }
    if (editForm.rate.trim() === '' || !(Number(editForm.rate) >= 0)) {
      toast(T('الأجر مطلوب ولا يكون سالبًا'), 'err'); return;
    }
    if (editForm.overtime.trim() !== '' && !(Number(editForm.overtime) >= 0)) {
      toast(T('معامل الإضافية لا يكون سالبًا'), 'err'); return;
    }
    requireAdmin(saveWorkerEdit);
  };

  const addWorker = async () => {
    const name = workerForm.name.trim();
    if (!name) { toast(T('اسم العامل مطلوب'), 'err'); return; }
    if (workerForm.rate.trim() === '' || !(Number(workerForm.rate) >= 0)) {
      toast(T('الأجر مطلوب ولا يكون سالبًا'), 'err'); return;
    }
    if (workerForm.overtime.trim() !== '' && !(Number(workerForm.overtime) >= 0)) {
      toast(T('معامل الإضافية لا يكون سالبًا'), 'err'); return;
    }
    try {
      const key = `${name}|${workerForm.phone.trim()}`;
      let id = createdWorkerRef.current?.key === key
        ? createdWorkerRef.current.id : null;
      if (!id) {
        id = await client.call('upsert_worker',
          [null, name, workerForm.phone.trim() || null]);
        createdWorkerRef.current = { key, id: id as string };
      }
      await client.call('set_worker_pay_rate',
        [id, todayStr(), workerForm.payType, Number(workerForm.rate), 0,
         workerForm.overtime.trim() ? Number(workerForm.overtime) : null]);
      createdWorkerRef.current = null;
      setWorkerForm({ name: '', phone: '', payType: 'monthly', rate: '', overtime: '' });
      setAddOpen(false);
      toast(T('أُضيف العامل مع أجره'), 'ok'); await reload();
    } catch (e: any) { toast(errMsg(e), 'err'); await reload(); }
  };

  const attendance = async (r: Row, action: 'present' | 'absent' | 'checkout') => {
    const clock = new Date();
    const now = new Date(`${attDate}T${pad2(clock.getHours())}:${pad2(clock.getMinutes())}:${pad2(clock.getSeconds())}`).toISOString();
    try {
      if (action === 'present')
        await client.call('set_attendance', [r.id, attDate, 'present', now, null]);
      else if (action === 'absent')
        await client.call('set_attendance', [r.id, attDate, 'absent', null, null]);
      else {
        if (!r.check_in) { toast(T('سجّل الحضور أولًا'), 'err'); return; }
        await client.call('set_attendance',
          [r.id, attDate, r.status === 'half_day' ? 'half_day' : 'present',
           r.check_in, now]);
      }
      toast(T('سُجّل الحضور/الانصراف'), 'ok'); await reload();
    } catch (e: any) { toast(dayErr(e), 'err'); }
  };

  const openDayClose = async (date: string = todayStr()) => {
    try {
      const preview = await client.call('preview_day_close', [date]);
      const list: Row[] = Array.isArray(preview) ? preview : [];
      setDayClose({ date, rows: list,
        checked: new Set(list.filter(r => !r.month_closed && !r.already_closed)
          .map(r => String(r.worker_id))) });
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const refreshDayClose = async () => {
    if (!dayClose) return;
    try {
      const preview = await client.call('preview_day_close', [dayClose.date]);
      const list: Row[] = Array.isArray(preview) ? preview : [];
      setDayClose(prev => prev ? { ...prev, rows: list,
        checked: new Set([...prev.checked].filter(id =>
          list.some(r => String(r.worker_id) === id && !r.month_closed))) }
        : prev);
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const confirmDayClose = async () => {
    if (!dayClose || dayClose.checked.size === 0) return;
    try {
      const r = await client.call('close_day_workers',
        [dayClose.date, [...dayClose.checked]]);
      toast(T('أُغلق اليوم: {0} عامل، {1} غائب، تأخر {2} دقيقة، إضافية {3} دقيقة',
        r?.workers ?? dayClose.checked.size, r?.absent ?? 0,
        r?.late_minutes ?? 0, r?.overtime_minutes ?? 0), 'ok');
      setDayClose(null);
      await loadDayState(dayClose.date); await reload();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };

  const saveAttendanceEdit = async () => {
    if (!attEdit) return;
    const editDate = attEdit.date ?? todayStr();
    const toIso = (t: string) =>
      t ? new Date(`${editDate}T${t}:00`).toISOString() : null;
    try {
      await client.call('set_attendance',
        [attEdit.row.id, editDate, attEdit.status,
         toIso(attEdit.checkIn), toIso(attEdit.checkOut)]);
      setAttEdit(null);
      // Inside the day-close confirmation, refresh the preview with the new
      // times; the snapshot itself is only frozen on manual confirmation.
      if (dayClose) await refreshDayClose();
      toast(T('حُفظت أوقات الحضور والانصراف'), 'ok'); await reload();
    } catch (e: any) { toast(dayErr(e), 'err'); }
  };

  const recordMoney = async () => {
    if (!statsFor) return;
    if (!(Number(moneyForm.amount) > 0)) {
      toast(T('المبلغ يجب أن يكون أكبر من صفر'), 'err'); return;
    }
    if (!moneyForm.date) { toast(T('اختر التاريخ'), 'err'); return; }
    try {
      if (moneyForm.kind === 'bonus')
        await client.call('record_worker_bonus',
          [statsFor.id, Number(moneyForm.amount), moneyForm.date,
           moneyForm.notes.trim() || null]);
      else
        await client.call('record_worker_payment',
          [statsFor.id, Number(moneyForm.amount), moneyForm.kind,
           moneyForm.method, moneyForm.date, moneyForm.notes.trim() || null]);
      setMoneyForm({ kind: 'bonus', amount: '', method: 'cash', date: todayStr(), notes: '' });
      toast(T('سُجّلت العملية للعامل'), 'ok');
      await loadStats(); await reload();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };

  const closeMonth = async () => {
    if (!closeFor) return;
    if (!/^\d{4}-\d{2}$/.test(closeMonthInput)) {
      toast(T('اختر الشهر'), 'err'); return;
    }
    if (closeMonthInput > todayStr().slice(0, 7)) {
      toast(T('لا يمكن إغلاق شهر مستقبلي'), 'err'); return;
    }
    try {
      const r = await client.call('close_worker_month',
        [closeFor.id, `${closeMonthInput}-01`]);
      setStmt({ ...r, worker_name: r.worker_name ?? closeFor.name,
                month_label: closeMonthInput });
      setCloseFor(null); setTab('statement');
      toast(T('أُغلق كشف الشهر'), 'ok'); await reload();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };

  const kindLabel = (k: string) =>
    k === 'advance' ? T('سلفة') : k === 'payment' ? T('دفع راتب') : T('مكافأة');

  return <Page buttons={[
      { color: '#16A34A', title: T('حضور اليوم'), icon: 'user-check', active: tab === 'today',
        badge: rows.filter(r => r.status === 'present').length,
        callback: () => setTab('today') },
      { color: '#3B82F6', title: T('الكشف الشهري'), icon: 'file-text', active: tab === 'statement',
        callback: () => setTab('statement') },
      { separator: true },
      ...(tab === 'today'
        ? [{ color: '#F59E0B', title: T('إغلاق اليوم'), icon: 'check', hot: true,
            callback: () => requireAdmin(() => openDayClose(attDate)) }]
        : [{ color: '#0EA5E9', title: T('تحديث'), icon: 'refresh',
            callback: () => void reload() }]),
      { color: '#3B82F6', title: T('إضافة عامل'), icon: 'plus',
        callback: () => setAddOpen(true) },
      { color: unlocked ? '#16A34A' : '#DC2626',
        title: unlocked ? T('مفتوح') : T('مقفل'),
        icon: unlocked ? 'unlock' : 'lock', active: unlocked,
        callback: () => { if (unlocked) setUnlockedUntil(0); } },
    ]}
    info={<>
      <InfoChip>{T('حاضر')}: {rows.filter(r => r.status === 'present').length}</InfoChip>
      <InfoChip>{T('غائب')}: {rows.filter(r => r.status === 'absent').length}</InfoChip>
    </>}
    infoRight={<InfoChip>{T('العمال')}: {rows.length}</InfoChip>}>
    {tab === 'today' ? (<>
      <div className="gm-actions gm-mb">
        <DateField label={T('يوم الحضور')} value={attDate} max={todayStr()}
          onChange={e => { if (e.target.value) setAttDate(e.target.value); }} />
        {closedIds.size > 0 && <>
          <Badge tone="wait">{T('اليوم مغلق')} ({closedIds.size})</Badge>
          <span className="gm-muted">
            {T('الحضور والأوقات مقفلة حتى إعادة افتتاح اليوم')}</span>
          <Button size="sm" icon="unlock"
            onClick={() => setReopen({ pw: '', err: '', busy: false })}>
            {T('إعادة افتتاح اليوم')}</Button>
        </>}
      </div>
      <DataTable emptyText={T("لا عمال بعد")} rows={rows} searchable paginable selectable columns={[
        { key: 'name', header: T('العامل'), render: r => <b>{r.name}</b> },
        { key: 'in', header: T('حضور'), render: r => r.check_in ? fmtTime(r.check_in) : '—' },
        { key: 'out', header: T('انصراف'), render: r => r.check_out ? fmtTime(r.check_out) : '—' },
        { key: 'ot', header: T('إضافية'), numeric: true, render: r => r.overtime_hours ?? '—' },
        { key: 'status', header: T('الحالة'), render: r => r.status
            ? <StatusBadge status={r.status} label={st(r.status)} /> : <Badge>{T("غير مسجل")}</Badge> },
        { key: 'act', header: '', render: r => {
            const checkedIn = !!r.check_in && !r.check_out;
            const checkedOut = !!r.check_out;
            const absent = r.status === 'absent';
            const dayClosed = closedIds.has(String(r.id));
            return (
            <span className="gm-actions">
              {checkedOut ? (
                <Button size="sm" disabled icon="check"
                  style={{ background: '#e2e8f0', borderColor: '#cbd5e1', color: '#64748b' }}>
                  {T("انصرف")}</Button>
              ) : checkedIn ? (
                <Button size="sm" icon="clock" disabled={dayClosed}
                  style={{ background: '#d97706', borderColor: '#b45309', color: '#ffffff' }}
                  onClick={() => requireAdmin(() => attendance(r, 'checkout'))}>
                  {T("انصرف الآن")}</Button>
              ) : (
                <Button size="sm" variant="gold" icon="user-check" disabled={dayClosed}
                  onClick={() => requireAdmin(() => attendance(r, 'present'))}>
                  {T("حضر الآن")}</Button>
              )}
              <Button size="sm" className="gm-btn--icon" icon="x"
                disabled={checkedOut || dayClosed}
                title={T("غائب")} aria-label={T("غائب")}
                style={absent
                  ? { background: '#dc2626', borderColor: '#b91c1c', color: '#ffffff' }
                  : undefined}
                variant={absent ? undefined : 'danger'}
                onClick={() => requireAdmin(() =>
                  attendance(r, absent ? 'present' : 'absent'))} />
              <Button size="sm" className="gm-btn--icon" icon="pencil"
                disabled={dayClosed}
                title={dayClosed ? T('اليوم مغلق') : T("تعديل الوقت")}
                aria-label={T("تعديل الوقت")}
                onClick={() => setAttEdit({
                  row: r, date: attDate, status: r.status ?? 'present',
                  checkIn: r.check_in ? fmtClock(r.check_in) : '',
                  checkOut: r.check_out ? fmtClock(r.check_out) : '' })} />
              <Button size="sm" className="gm-btn--icon" icon="file-text"
                title={T("كشف العامل")} aria-label={T("كشف العامل")}
                onClick={() => { setStatsFor(r); setStatsMonth(todayStr().slice(0, 7)); setStats(null); }} />
              <Button size="sm" className="gm-btn--icon" icon="check"
                title={T("إغلاق الشهر")} aria-label={T("إغلاق الشهر")}
                onClick={() => {
                  setCloseFor(r); setCloseMonthInput(prevMonthStr());
                }} />
            </span>); } },
      ]} />
    </>) : stmt ? (
      <div className="gm-grid">
        <WorkerStatementCard name={stmt.worker_name ?? T("العامل")}
          monthLabel={stmt.month_label ?? String(stmt.month ?? '').slice(0, 7)}
          base={Number(stmt.base ?? stmt.base_amount)}
          lateDeduction={Number(stmt.late_deduction ?? 0)}
          serviceEarnings={Number(stmt.service_earnings ?? 0)}
          overtimeAmount={Number(stmt.overtime_amount)} bonuses={Number(stmt.bonuses)}
          taken={Number(stmt.taken)} remaining={Number(stmt.remaining)} />
      </div>
    ) : <Card><EmptyState text={T("أغلق شهر عامل من تبويب حضور اليوم لعرض كشفه")} /></Card>}

    {addOpen && <Modal title={T("إضافة عامل")} onClose={() => setAddOpen(false)} wide
      actions={<><Button onClick={() => setAddOpen(false)} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => requireAdmin(addWorker)} icon="plus">{T("إضافة العامل")}</Button></>}>
      <FormGrid>
        <TextField label={T("الاسم")} value={workerForm.name}
          onChange={e => setWorkerForm({ ...workerForm, name: e.target.value })} />
        <TextField label={T("الهاتف")} value={workerForm.phone}
          onChange={e => setWorkerForm({ ...workerForm, phone: e.target.value })} />
        <SelectField label={T("نوع الأجر")} value={workerForm.payType}
          onChange={e => setWorkerForm({ ...workerForm, payType: e.target.value })}
          options={[{ value: 'monthly', label: T('شهري') },
                    { value: 'daily', label: T('يومي') }]} />
        <NumberField label={workerForm.payType === 'monthly' ? T('الأجر الشهري دج') : T('الأجر اليومي دج')}
          value={workerForm.rate}
          onChange={e => setWorkerForm({ ...workerForm, rate: e.target.value })} />
        <NumberField label={T("معامل الإضافية (اختياري)")} value={workerForm.overtime}
          step="0.05" min="0" hint={T("فارغ = قيمة الإعدادات")}
          onChange={e => setWorkerForm({ ...workerForm, overtime: e.target.value })} />
      </FormGrid>
    </Modal>}

    {statsFor && <Modal xl title={`${T("كشف العامل")} — ${stats?.worker_name ?? statsFor.name}`}
      subtitle={stats?.closed ? T("هذا الشهر مغلق") : undefined}
      onClose={() => setStatsFor(null)}
      actions={<Button onClick={() => setStatsFor(null)} icon="x">{T("إغلاق")}</Button>}>
      <div className="gm-actions gm-mb">
        <TextField label={T("الشهر")} type="month" value={statsMonth}
          max={todayStr().slice(0, 7)}
          onChange={e => { if (e.target.value) setStatsMonth(e.target.value); }} />
        {stats && <Badge tone={stats.closed ? 'wait' : 'ok'}>
          {stats.closed ? T('شهر مغلق') : T('شهر مفتوح')}</Badge>}
      </div>
      {!stats ? <div className="gm-muted">{T("جارٍ التحميل…")}</div> : <>
        <div className="gm-grid">
          <StatCard title={T("أيام الحضور")} value={Number(stats.present_days ?? 0)} />
          <StatCard title={T("أيام الغياب")} value={Number(stats.absent_days ?? 0)} />
          <StatCard title={T("ساعات إضافية")} value={Number(stats.overtime_hours ?? 0)} />
          <StatCard title={T("مبلغ الإضافية")} value={Number(stats.overtime_amount ?? 0)} currency="دج" />
          <StatCard title={T("الأساسي المستحق")} value={Number(stats.base ?? 0)} currency="دج"
            sub={stats.paid_days != null
              ? `${T("أيام مدفوعة")}: ${Number(stats.paid_days)}` : undefined} />
          {stats.monthly_salary != null &&
            <StatCard title={T("الراتب الشهري")}
              value={Number(stats.monthly_salary)} currency="دج" />}
          <StatCard title={T("ساعات التأخر")}
            value={Math.round(((Number(stats.late_minutes ?? 0)
              + Number(stats.early_minutes ?? 0)) / 60) * 100) / 100} />
          <StatCard title={T("خصم التأخر")} value={Number(stats.late_deduction ?? 0)} currency="دج" />
          <StatCard title={T("أجر اليوم")} value={Number(stats.daily_rate ?? 0)} currency="دج" />
          <StatCard title={T("أجر الساعة")} value={Number(stats.hourly_rate ?? 0)} currency="دج" />
          <StatCard title={T("المكافآت")} value={Number(stats.bonuses ?? 0)} currency="دج" />
          <StatCard title={T("التسليف")} value={Number(stats.advances ?? 0)} currency="دج" />
          <StatCard title={T("دفع للعامل")} value={Number(stats.payments ?? 0)} currency="دج" />
          <StatCard title={T("أرباح الخدمات")} value={Number(stats.service_earnings ?? 0)} currency="دج" />
          <StatCard title={T("المتبقي")} value={Number(stats.remaining ?? 0)} currency="دج" />
        </div>

        <SectionTitle>{T("تعديل معلومات العامل")}</SectionTitle>
        <Card>
          <FormGrid>
            <TextField label={T("الاسم")} value={editForm.name}
              onChange={e => setEditForm({ ...editForm, name: e.target.value })} />
            <TextField label={T("الهاتف")} value={editForm.phone}
              onChange={e => setEditForm({ ...editForm, phone: e.target.value })} />
            <SelectField label={T("نوع الأجر")} value={editForm.payType}
              disabled={stats.pay_type != null}
              hint={stats.pay_type != null
                ? T('نوع الأجر لا يُغيَّر')
                : T('اختر نوع الأجر مرة واحدة: لا يمكن تغييره بعدها')}
              onChange={e => setEditForm({ ...editForm, payType: e.target.value })}
              options={[{ value: 'monthly', label: T('شهري') },
                        { value: 'daily', label: T('يومي') },
                        { value: 'per_service', label: T('لكل خدمة') }]} />
            <NumberField label={editForm.payType === 'monthly' ? T('الأجر الشهري دج')
                : editForm.payType === 'daily' ? T('الأجر اليومي دج') : T('أجر الخدمة دج')}
              value={editForm.rate}
              onChange={e => setEditForm({ ...editForm, rate: e.target.value })} />
            <NumberField label={T("معامل الإضافية (اختياري)")} value={editForm.overtime}
              step="0.05" min="0"
              hint={T("القيمة الحالية الفعلية · فارغ = قيمة الإعدادات")}
              onChange={e => setEditForm({ ...editForm, overtime: e.target.value })} />
          </FormGrid>
          <Button variant="gold" onClick={requestSaveWorkerEdit} icon="check">{T("حفظ التعديلات")}</Button>
        </Card>

        <SectionTitle>{T("إضافة عملية")}</SectionTitle>
        {stats.closed
          ? <div className="gm-muted">{T("الشهر مغلق: لا يمكن إضافة عمليات إليه")}</div>
          : <Card>
            <FormGrid>
              <SelectField label={T("النوع")} value={moneyForm.kind}
                onChange={e => setMoneyForm({ ...moneyForm, kind: e.target.value })}
                options={[{ value: 'bonus', label: T('مكافأة') },
                          { value: 'advance', label: T('سلفة') },
                          { value: 'payment', label: T('دفع راتب') }]} />
              <NumberField label={T("المبلغ دج")} value={moneyForm.amount}
                onChange={e => setMoneyForm({ ...moneyForm, amount: e.target.value })} />
              {moneyForm.kind !== 'bonus' &&
                <SelectField label={T("طريقة الدفع")} value={moneyForm.method}
                  onChange={e => setMoneyForm({ ...moneyForm, method: e.target.value })}
                  options={PAYMENT_METHODS()} />}
              <DateField label={T("التاريخ")} value={moneyForm.date}
                onChange={e => setMoneyForm({ ...moneyForm, date: e.target.value })} />
              <TextField label={T("ملاحظات")} value={moneyForm.notes}
                onChange={e => setMoneyForm({ ...moneyForm, notes: e.target.value })} />
            </FormGrid>
            <Button variant="gold" onClick={() => requireAdmin(recordMoney)} icon="plus">{T("تسجيل العملية")}</Button>
          </Card>}

        <SectionTitle>{T("المكافآت")}</SectionTitle>
        <DataTable emptyText={T("لا مكافآت هذا الشهر")} rows={(stats.bonus_list ?? []) as Row[]} columns={[
          { key: 'd', header: T('التاريخ'), render: r => String(r.earned_on).slice(0, 10) },
          { key: 'a', header: T('المبلغ'), numeric: true, render: r => <Money value={Number(r.amount)} /> },
          { key: 'n', header: T('ملاحظات'), render: r => r.notes ?? '—' },
        ]} />
        <SectionTitle>{T("السلف والدفعات")}</SectionTitle>
        <DataTable emptyText={T("لا سلف ولا دفعات هذا الشهر")} rows={(stats.payment_list ?? []) as Row[]} columns={[
          { key: 'd', header: T('التاريخ'), render: r => String(r.paid_on).slice(0, 10) },
          { key: 'k', header: T('النوع'), render: r => <Badge tone={r.kind === 'advance' ? 'wait' : 'ok'}>{kindLabel(r.kind)}</Badge> },
          { key: 'a', header: T('المبلغ'), numeric: true, render: r => <Money value={Number(r.amount)} /> },
          { key: 'm', header: T('طريقة الدفع'), render: r => r.method ?? '—' },
          { key: 'n', header: T('ملاحظات'), render: r => r.notes ?? '—' },
        ]} />
        <SectionTitle>{T("أيام الحضور والغياب")}</SectionTitle>
        <DataTable emptyText={T("لا حضور مسجل هذا الشهر")} rows={(stats.attendance_list ?? []) as Row[]} columns={[
          { key: 'd', header: T('اليوم'), render: r => String(r.work_date).slice(0, 10) },
          { key: 's', header: T('الحالة'), render: r => <StatusBadge status={r.status} label={st(r.status)} /> },
          { key: 'in', header: T('حضور'), render: r => r.check_in ? fmtTime(r.check_in) : '—' },
          { key: 'out', header: T('انصراف'), render: r => r.check_out ? fmtTime(r.check_out) : '—' },
          { key: 'late', header: T('تأخر (دقيقة)'), numeric: true,
            render: r => r.late_minutes != null || r.early_minutes != null
              ? Number(r.late_minutes ?? 0) + Number(r.early_minutes ?? 0) : '—' },
          { key: 'otm', header: T('إضافية (دقيقة)'), numeric: true,
            render: r => r.overtime_minutes != null ? Number(r.overtime_minutes) : '—' },
        ]} />
      </>}
    </Modal>}


    {dayClose && (() => {
      const checkedRows = dayClose.rows.filter(r =>
        dayClose.checked.has(String(r.worker_id)));
      const sum = (k: string) => checkedRows.reduce(
        (a, r) => a + Number(r[k] ?? 0), 0);
      const toggle = (r: Row, on: boolean) => {
        const next = new Set(dayClose.checked);
        if (on) next.add(String(r.worker_id)); else next.delete(String(r.worker_id));
        setDayClose({ ...dayClose, checked: next });
      };
      return <Modal xl title={T("تأكيد إغلاق اليوم")}
        subtitle={T("راجع إغلاق كل عامل وحدّد من يُغلق يومه؛ غير المحدد يبقى مفتوحاً.")}
        onClose={() => setDayClose(null)}
        actions={<><Button onClick={() => setDayClose(null)} icon="x">{T("إلغاء")}</Button>
          <Button variant="gold" icon="check" disabled={dayClose.checked.size === 0}
            onClick={() => requireAdmin(confirmDayClose)}>
            {T("تأكيد إغلاق المحددين ({0})", dayClose.checked.size)}</Button></>}>
        <div className="gm-actions">
          <DateField label={T("تاريخ الإغلاق")} value={dayClose.date}
            max={todayStr()}
            onChange={e => { if (e.target.value) void openDayClose(e.target.value); }} />
          <Button size="sm" onClick={() => setDayClose({ ...dayClose,
            checked: new Set(dayClose.rows.filter(r => !r.month_closed)
              .map(r => String(r.worker_id))) })}>{T("تحديد الكل")}</Button>
          <Button size="sm" onClick={() => setDayClose({ ...dayClose,
            checked: new Set() })}>{T("إلغاء التحديد")}</Button>
          {dayClose.rows.some(r => r.already_closed) && <>
            <Badge tone="wait">{T('اليوم مغلق')}</Badge>
            <Button size="sm" icon="unlock" onClick={() => {
              setAttDate(dayClose.date);
              setReopen({ pw: '', err: '', busy: false });
            }}>{T('إعادة افتتاح اليوم')}</Button>
          </>}
        </div>
        <div className="gm-mt">
        <DataTable emptyText={T("لا عمال بعد")}
          rows={dayClose.rows.map((r): Row => ({ ...r, id: String(r.worker_id) }))}
          footer={<tr>
            <td colSpan={8}><b>{T("مجموع المحددين")}</b></td>
            <td className="is-num"><b><Money value={sum('earned_amount')} /></b></td>
            <td className="is-num"><b><Money value={sum('late_deduction')} /></b></td>
            <td className="is-num"><b><Money value={sum('overtime_amount')} /></b></td>
            <td className="is-num"><b><Money value={sum('net_day')} /></b></td>
            <td></td>
          </tr>}
          columns={[
            { key: 'chk', header: '', sortable: false, render: r =>
              <input type="checkbox" disabled={!!r.month_closed || !!r.already_closed}
                checked={dayClose.checked.has(String(r.worker_id))}
                onChange={e => toggle(r, e.target.checked)} /> },
            { key: 'worker_name', header: T("العامل"), render: r => <>
              <b>{r.worker_name}</b>{' '}
              {r.already_closed && <Badge tone="ok">{T("مغلق")}</Badge>}
              {r.month_closed && <Badge tone="wait">{T("شهر مغلق")}</Badge>}</> },
            { key: 'status', header: T("الحالة"), render: r => r.recorded
              ? <StatusBadge status={r.status} label={st(r.status)} />
              : <Badge tone="urgent">{T("غير مسجل")}</Badge> },
            { key: 'check_in', header: T("حضور"),
              render: r => r.check_in ? fmtTime(r.check_in) : '—' },
            { key: 'check_out', header: T("انصراف"),
              render: r => r.check_out ? fmtTime(r.check_out) : '—' },
            { key: 'late_minutes', header: T("تأخر (دقيقة)"), numeric: true,
              render: r => Number(r.late_minutes ?? 0) },
            { key: 'early_minutes', header: T("انصراف مبكر (دقيقة)"), numeric: true,
              render: r => Number(r.early_minutes ?? 0) },
            { key: 'overtime_minutes', header: T("إضافية (دقيقة)"), numeric: true,
              render: r => Number(r.overtime_minutes ?? 0) },
            { key: 'earned_amount', header: T("المستحق"), numeric: true,
              render: r => <Money value={Number(r.earned_amount ?? 0)} /> },
            { key: 'late_deduction', header: T("خصم التأخر"), numeric: true,
              render: r => <Money value={Number(r.late_deduction ?? 0)} /> },
            { key: 'overtime_amount', header: T("مبلغ الإضافية"), numeric: true,
              render: r => <Money value={Number(r.overtime_amount ?? 0)} /> },
            { key: 'net_day', header: T("صافي اليوم"), numeric: true,
              render: r => <b><Money value={Number(r.net_day ?? 0)} /></b> },
            { key: 'edit', header: '', sortable: false, render: (r: Row) => {
              const workerRow: Row = rows.find(w => String(w.id) === String(r.worker_id))
                ?? { id: String(r.worker_id), name: r.worker_name, status: r.status,
                     check_in: r.check_in, check_out: r.check_out };
              return <Button size="sm" icon="pencil"
                disabled={!!r.month_closed || !!r.already_closed}
                title={r.already_closed ? T('اليوم مغلق') : undefined}
                onClick={() => setAttEdit({ row: workerRow, date: dayClose.date,
                  status: r.status ?? 'present',
                  checkIn: r.check_in ? fmtClock(r.check_in) : '',
                  checkOut: r.check_out ? fmtClock(r.check_out) : '' })}>
                {T("تعديل الوقت")}</Button>; } },
          ]} />
        </div>
      </Modal>;
    })()}

    {attEdit && <Modal title={T("تعديل أوقات {0}", attEdit.row.name)}
      onClose={() => setAttEdit(null)}
      actions={<><Button onClick={() => setAttEdit(null)} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => requireAdmin(saveAttendanceEdit)} icon="check">
          {T("حفظ التعديلات")}</Button></>}>
      <FormGrid>
        <SelectField label={T("الحالة")} value={attEdit.status}
          onChange={e => setAttEdit({ ...attEdit, status: e.target.value })}
          options={['present', 'absent', 'half_day', 'paid_leave', 'unpaid_leave', 'rest']
            .map(v => ({ value: v, label: st(v) }))} />
        <TimeField label={T("وقت الحضور")} value={attEdit.checkIn}
          onChange={e => setAttEdit({ ...attEdit, checkIn: e.target.value })} />
        <TimeField label={T("وقت الانصراف")} value={attEdit.checkOut}
          onChange={e => setAttEdit({ ...attEdit, checkOut: e.target.value })} />
      </FormGrid>
      <div className="gm-muted">{T("وقت فارغ = الوقت الرسمي لبدء أو انتهاء العمل")}</div>
      {(attEdit.date ?? attDate) === attDate && closedIds.has(String(attEdit.row.id)) &&
        <div className="gm-mt"><AlertBanner tone="warn">
          {T('اليوم مغلق: أعد افتتاح اليوم بكلمة سر المسؤول قبل التعديل')}
        </AlertBanner></div>}
    </Modal>}

    {closeFor && <Modal title={T("إغلاق شهر {0}", closeFor.name)}
      onClose={() => setCloseFor(null)}
      actions={<><Button onClick={() => setCloseFor(null)} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => requireAdmin(closeMonth)} icon="check">{T("إغلاق الشهر")}</Button></>}>
      <AlertBanner tone="warn">
        {T("بعد الإغلاق لا يمكن إعادة فتح الشهر ولا تعديل حضوره أو مدفوعاته.")}
      </AlertBanner>
      <div className="gm-mt">
        <FormGrid>
          <TextField label={T("الشهر")} type="month" value={closeMonthInput}
            max={todayStr().slice(0, 7)}
            onChange={e => setCloseMonthInput(e.target.value)} />
        </FormGrid>
      </div>
    </Modal>}

    {reopen && <Modal title={T('إعادة افتتاح اليوم')}
      subtitle={T('أدخل كلمة سر المسؤول في كل مرة. بعد الافتتاح يمكن تعديل الحضور والأوقات، ثم يُغلق اليوم من جديد بزر إغلاق اليوم.')}
      onClose={() => setReopen(null)}
      actions={<><Button onClick={() => setReopen(null)} icon="x">{T('إلغاء')}</Button>
        <Button variant="gold" icon="unlock" disabled={reopen.busy || !reopen.pw}
          onClick={() => void doReopenDay()}>
          {reopen.busy ? T('جارٍ الافتتاح…') : T('إعادة افتتاح اليوم')}</Button></>}>
      <FormGrid>
        <TextField label={T('كلمة سر المسؤول')} type="password" value={reopen.pw}
          autoComplete="current-password"
          onChange={e => setReopen({ ...reopen, pw: e.target.value })}
          onKeyDown={e => { if (e.key === 'Enter') void doReopenDay(); }} />
      </FormGrid>
      {reopen.err && <div className="gm-mt">
        <AlertBanner tone="warn">{reopen.err}</AlertBanner></div>}
    </Modal>}
    {pwOpen && <Modal title={pwSet === false
        ? T("تعيين كلمة سر المسؤول") : T("كلمة سر المسؤول")}
      subtitle={pwSet === false
        ? T("أول مرة: عيّن كلمة سر تحمي العمليات الحساسة (إضافة عامل، حضور، إغلاق شهر، مكافآت ودفعات). القراءة تبقى حرة.")
        : T("هذه العملية حساسة وتتطلب كلمة سر المسؤول. يبقى الفتح 10 دقائق.")}
      onClose={() => { setPwOpen(false); pendingRef.current = null; }}
      actions={<><Button onClick={() => { setPwOpen(false); pendingRef.current = null; }} icon="x">{T("إلغاء")}</Button>
        <Button variant="gold" onClick={() => void submitPassword()} icon="unlock"
          disabled={pwSet === null}>{pwSet === false ? T("تعيين وفتح") : T("فتح")}</Button></>}>
      {pwSet === null
        ? <div className="gm-muted">{T("جارٍ التحميل…")}</div>
        : <FormGrid>
          <TextField label={T("كلمة سر المسؤول")} type="password" value={pw}
            autoComplete={pwSet === false ? 'new-password' : 'current-password'}
            onChange={e => setPw(e.target.value)}
            onKeyDown={e => { if (e.key === 'Enter') void submitPassword(); }} />
          {pwSet === false &&
            <TextField label={T("تأكيد كلمة السر")} type="password" value={pw2}
              autoComplete="new-password"
              onChange={e => setPw2(e.target.value)}
              onKeyDown={e => { if (e.key === 'Enter') void submitPassword(); }} />}
        </FormGrid>}
      {pwErr && <div className="gm-mt"><AlertBanner tone="warn">{pwErr}</AlertBanner></div>}
    </Modal>}
  </Page>;
}

/* ---------------- Payments, invoices, expenses ---------------- */
export function Payments() {
  const toast = useToast();
  const { rows, reload } = useView('invoice_balances');
  const debts = useView('customer_balances');
  const [form, setForm] = useState(
    { customer: '', invoice: '', amount: '', method: 'cash' });
  const owing = debts.rows.filter(r => Number(r.debt) > 0);
  const [tab, setTab] = useState<'payments' | 'debts'>(
    () => takeNavPreset('gm-payments-tab') === 'debts' ? 'debts' : 'payments');
  const [selDebtor, setSelDebtor] = useState<string | null>(null);
  const payable = rows.filter(r => r.status === 'approved'
    && Number(r.remaining) > 0 && r.customer_id === form.customer);
  const selectedInvoice = payable.find(r => r.id === form.invoice);
  const record = async () => {
    if (!form.customer) { toast(T('اختر الزبون'), 'err'); return; }
    if (!selectedInvoice) { toast(T('اختر فاتورة معتمدة بمتبقٍ'), 'err'); return; }
    const amount = Number(form.amount);
    if (!(amount > 0)) { toast(T('المبلغ يجب أن يكون أكبر من صفر'), 'err'); return; }
    if (amount > Number(selectedInvoice.remaining)) {
      toast(T('المبلغ أكبر من متبقي الفاتورة'), 'err'); return;
    }
    try {
      await client.call('record_customer_payment',
        [form.customer, amount, form.method,
         [{ invoice_id: selectedInvoice.id, amount }], todayStr(), null]);
      setForm({ customer: '', invoice: '', amount: '', method: 'cash' });
      toast(T('سُجّلت الدفعة'), 'ok');
      await Promise.all([reload(), debts.reload()]);
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  return <Page buttons={[
      { color: '#16A34A', title: T('المدفوعات'), icon: 'banknote', active: tab === 'payments',
        callback: () => setTab('payments') },
      { color: '#EF4444', title: T('الديون'), icon: 'file-text', active: tab === 'debts',
        badge: owing.length, callback: () => setTab('debts') },
      { separator: true },
      { color: '#F59E0B', title: T('تسجيل دفعة'), icon: 'plus', hot: true,
        disabled: tab === 'debts' && !selDebtor,
        callback: () => {
          if (tab === 'debts' && selDebtor) {
            setForm(f => ({ ...f, customer: selDebtor, invoice: '', amount: '' }));
            setTab('payments');
          } else void record();
        } },
      { color: '#0EA5E9', title: T('تحديث'), icon: 'refresh',
        callback: () => { void reload(); void debts.reload(); } },
    ]}
    info={tab === 'payments'
      ? <InfoChip>Σ {T('المدفوع')}: <Money value={rows.reduce((sum, r) => sum + Number(r.paid ?? 0), 0)} /></InfoChip>
      : <InfoChip>Σ {T('الدين')}: <Money value={owing.reduce((sum, r) => sum + Number(r.debt ?? 0), 0)} /></InfoChip>}
    infoRight={<InfoChip>{T('المدينون')}: {owing.length}</InfoChip>}>
    {tab === 'payments' && <>
    <Card title={T("تسجيل دفعة زبون")}>
      {owing.length === 0
        ? <div className="gm-muted">{T("لا زبائن عليهم دين حاليًا")}</div>
        : <>
          <FormGrid>
            <SelectField label={T("الزبون")} value={form.customer}
              onChange={e => setForm({ ...form, customer: e.target.value, invoice: '', amount: '' })}
              options={[{ value: '', label: T('— اختر الزبون —') },
                ...defaultsFirst(owing, isDefaultCustomer).map(c => ({ value: c.id,
                  label: T('{0} (الدين {1} دج)', displayCustomerName(c.name),
                    Number(c.debt).toLocaleString('fr-DZ')) }))]} />
            <SelectField label={T("الفاتورة")} value={form.invoice}
              onChange={e => {
                const inv = payable.find(r => r.id === e.target.value);
                setForm({ ...form, invoice: e.target.value,
                  amount: inv ? String(inv.remaining) : form.amount });
              }}
              options={[{ value: '', label: form.customer
                  ? T('— اختر الفاتورة —') : T('— اختر الزبون أولًا —') },
                ...payable.map(r => ({ value: r.id,
                  label: T('{0}/{1} — المتبقي {2} دج', r.year, r.number,
                    Number(r.remaining).toLocaleString('fr-DZ')) }))]} />
            <NumberField label={T("المبلغ دج")} value={form.amount}
              onChange={e => setForm({ ...form, amount: e.target.value })} />
            <SelectField label={T("طريقة الدفع")} value={form.method}
              onChange={e => setForm({ ...form, method: e.target.value })}
              options={PAYMENT_METHODS()} />
          </FormGrid>
          <Button variant="gold" onClick={() => void record()} icon="banknote">{T("تسجيل الدفعة")}</Button>
        </>}
    </Card>
    <SectionTitle>{T("فواتير ومتبقيها")}</SectionTitle>
    <DataTable emptyText={T("لا فواتير بعد")} rows={rows} searchable paginable selectable columns={[
      { key: 'number', header: T('الفاتورة'), render: r => r.number ? `${r.year}/${r.number}` : T('مسودة') },
      { key: 'customer', header: T('الزبون'), render: r => r.customer_name ?? '—' },
      { key: 'status', header: T('الحالة'), render: r => <InvoiceStatus r={r} /> },
      { key: 'ttc', header: 'TTC', numeric: true, render: r => <TintedMoney tone="net" value={Number(r.total_ttc)} /> },
      { key: 'paid', header: T('المدفوع'), numeric: true, render: r => <TintedMoney tone="paid" value={Number(r.paid)} /> },
      { key: 'rem', header: T('المتبقي'), numeric: true, render: r => <TintedMoney tone="rest" value={Number(r.remaining)} /> },
    ]} />
    </>}
    {tab === 'debts' && <>
    <DataTable emptyText={T("لا ديون")} rows={owing}
      searchable paginable pageSize={15} selectable
      selectedId={selDebtor} onSelect={r => setSelDebtor(r.id)} columns={[
      { key: 'name', header: T('الزبون'), render: r => <b>{r.name}</b> },
      { key: 'type', header: T('النوع'), render: r =>
          <StatusBadge status={r.customer_type ?? 'walk_in'} label={st(r.customer_type ?? 'walk_in')} /> },
      { key: 'phone', header: T('الهاتف'), render: r => r.phone ?? '—' },
      { key: 'debt', header: T('الدين'), numeric: true, render: r => <TintedMoney tone="rest" value={Number(r.debt)} /> },
    ]} />
    </>}
  </Page>;
}

export function Invoices() {
  const toast = useToast();
  const { rows, reload } = useView('invoice_balances');
  const [confirm, setConfirm] = useState<string | null>(null);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [jobRef, setJobRef] = useState<JobRef | null>(null);
  const selected = rows.find(r => r.id === selectedId) ?? null;
  const approve = async (id: string) => {
    try {
      const r = await client.call('approve_invoice', [id]);
      setConfirm(null); toast(T('اعتُمدت الفاتورة {0}', r.number), 'ok'); await reload();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const reopen = async (id: string) => {
    try {
      await client.call('reopen_invoice', [id]);
      toast(T('أُعيد فتح الفاتورة'), 'ok'); await reload();
    } catch (e: any) {
      toast(errMsg(e).includes('GM_INVOICE_HAS_PAYMENTS')
        ? T('لا يمكن إعادة الفتح بعد قبض دفعات') : errMsg(e), 'err');
    }
  };
  const openJobCard = async () => {
    if (!selected) return;
    if (selected.work_order_id) {
      setJobRef({ jobId: selected.job_id ?? null,
        workOrderId: selected.work_order_id, appointmentId: null });
      return;
    }
    try {
      const jobs = await client.view('jobs');
      const job = jobs.find((j: Row) => j.invoice_id === selected.id);
      if (job) setJobRef({ jobId: job.id, workOrderId: job.work_order_id ?? null,
        appointmentId: job.appointment_id ?? null });
      else toast(T('هذه الفاتورة ليست مرتبطة بمهمة إصلاح'), 'err');
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  return <Page buttons={[
      { color: '#F59E0B', title: T('فتح بطاقة المهمة'), icon: 'wrench', hot: true,
        disabled: !selected, callback: () => void openJobCard() },
      { color: '#16A34A', title: T('اعتماد'), icon: 'check',
        disabled: !selected || selected.status !== 'draft',
        callback: () => { if (selected) setConfirm(selected.id); } },
      { color: '#0891B2', title: T('إعادة فتح الفاتورة'), icon: 'refresh',
        disabled: !selected || selected.status !== 'approved',
        callback: () => { if (selected) void reopen(selected.id); } },
    ]}
    info={<>
      <InfoChip>Σ TTC: <Money value={rows.reduce((sum, r) => sum + Number(r.total_ttc ?? 0), 0)} /></InfoChip>
      <InfoChip>{T('المدفوع')}: <Money value={rows.reduce((sum, r) => sum + Number(r.paid ?? 0), 0)} /></InfoChip>
      <InfoChip>{T('المتبقي')}: <Money value={rows.reduce((sum, r) => sum + Number(r.remaining ?? 0), 0)} /></InfoChip>
    </>}
    infoRight={<InfoChip>{T('التحديد')}: {selected ? 1 : 0} / {rows.length}</InfoChip>}>
    <DataTable emptyText={T("لا فواتير بعد")} rows={rows}
      searchable paginable pageSize={15} selectable
      selectedId={selectedId} onSelect={r => setSelectedId(r.id)} columns={[
      { key: 'number', header: T('الفاتورة'), render: r => r.number ? `${r.year}/${r.number}` : T('مسودة') },
      { key: 'customer', header: T('الزبون'), render: r => r.customer_name ?? '—' },
      { key: 'tva', header: 'TVA', render: r => r.with_tva ? <Badge tone="info">{T("بـ TVA")}</Badge> : <Badge>{T("بدون")}</Badge> },
      { key: 'status', header: T('الحالة'), render: r => <InvoiceStatus r={r} /> },
      { key: 'ht', header: 'HT', numeric: true, render: r => <Money value={Number(r.total_ht)} /> },
      { key: 'ttc', header: 'TTC', numeric: true, render: r => <TintedMoney tone="net" value={Number(r.total_ttc)} /> },
      { key: 'paid', header: T('المدفوع'), numeric: true, render: r => <TintedMoney tone="paid" value={Number(r.paid ?? 0)} /> },
      { key: 'remaining', header: T('المتبقي'), numeric: true, render: r => <TintedMoney tone="rest" value={Number(r.remaining ?? 0)} /> },
    ]} />
    {confirm && <ConfirmDialog title={T("اعتماد الفاتورة؟")}
      body={T("بعد الاعتماد تُجمَّد البنود ونسبتا TVA، ويمكن إعادة فتح الفاتورة ما لم تُقبض دفعات عليها.")}
      confirmLabel={T("اعتماد")} cancelLabel={T("إلغاء")}
      onConfirm={() => void approve(confirm)} onCancel={() => setConfirm(null)} />}
    {jobRef && typeof jobRef === 'object' && <JobCardPopup jobId={jobRef.jobId} workOrderId={jobRef.workOrderId} appointmentId={jobRef.appointmentId} onClose={() => setJobRef(null)} />}
  </Page>;
}

export function Expenses() {
  const toast = useToast();
  const { rows, reload } = useView('expenses');
  const cats = useView('expense_categories');
  const [form, setForm] = useState({ categoryId: '', amount: '', notes: '' });
  const [filter, setFilter] = useState('');
  const [manage, setManage] = useState(false);
  const [newName, setNewName] = useState('');
  const [edits, setEdits] = useState<Record<string, string>>({});
  const activeCats = cats.rows.filter(c => c.is_active !== false);
  const shown = filter
    ? rows.filter(r => String(r.category_id ?? '') === filter
        || (!r.category_id && r.category === cats.rows.find(c => c.id === filter)?.name))
    : rows;
  const save = async () => {
    if (!form.categoryId) { toast(T('اختر فئة المصروف'), 'err'); return; }
    if (!(Number(form.amount) > 0)) {
      toast(T('المبلغ يجب أن يكون أكبر من صفر'), 'err'); return;
    }
    try {
      await client.call('record_expense',
        [form.categoryId, Number(form.amount), todayStr(), form.notes.trim() || null]);
      setForm({ categoryId: form.categoryId, amount: '', notes: '' });
      toast(T('سُجّل المصروف'), 'ok'); await reload(); await cats.reload();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const addCategory = async () => {
    if (!newName.trim()) { toast(T('اسم الفئة مطلوب'), 'err'); return; }
    try {
      await client.call('upsert_expense_category', [null, newName.trim()]);
      setNewName(''); toast(T('أُضيفت الفئة'), 'ok'); await cats.reload();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const renameCategory = async (c: Row) => {
    const name = (edits[c.id] ?? c.name).trim();
    if (!name) { toast(T('اسم الفئة مطلوب'), 'err'); return; }
    try {
      await client.call('upsert_expense_category', [c.id, name]);
      toast(T('حُدّثت الفئة'), 'ok'); await cats.reload(); await reload();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const deleteCategory = async (c: Row) => {
    try {
      await client.call('delete_expense_category', [c.id]);
      if (filter === c.id) setFilter('');
      if (form.categoryId === c.id) setForm({ ...form, categoryId: '' });
      toast(T('حُذفت الفئة'), 'ok'); await cats.reload();
    } catch (e: any) {
      toast(errMsg(e).includes('GM_CATEGORY_IN_USE')
        ? T('لا يمكن حذف فئة مستعملة في مصاريف مسجلة') : errMsg(e), 'err');
    }
  };
  return <Page buttons={[
      { color: '#EF4444', title: T('مصروف جديد'), icon: 'plus', callback: () => void save() },
      { color: '#64748B', title: T('إدارة الفئات'), icon: 'sliders', callback: () => setManage(true) },
      { color: '#0EA5E9', title: T('تحديث'), icon: 'refresh',
        callback: () => { void reload(); void cats.reload(); } },
    ]}
    info={<InfoChip>Σ {T('المصاريف')}: <Money value={shown.reduce((sum, r) => sum + Number(r.amount ?? 0), 0)} /></InfoChip>}
    infoRight={<InfoChip>{shown.length} / {rows.length}</InfoChip>}>
    <Card>
      <FormGrid>
        <SelectField label={T("الفئة")} value={form.categoryId}
          onChange={e => setForm({ ...form, categoryId: e.target.value })}
          options={[{ value: '', label: T('— اختر فئة —') },
            ...activeCats.map(c => ({ value: c.id, label: c.name }))]} />
        <NumberField label={T("المبلغ دج")} value={form.amount}
          onChange={e => setForm({ ...form, amount: e.target.value })} />
        <TextField label={T("ملاحظات")} value={form.notes}
          onChange={e => setForm({ ...form, notes: e.target.value })} />
      </FormGrid>
      <Button variant="gold" onClick={() => void save()} icon="banknote">{T("تسجيل مصروف")}</Button>
    </Card>
    <SectionTitle>{T("المصاريف المسجلة")}</SectionTitle>
    <FormGrid>
      <SelectField label={T("تصفية حسب الفئة")} value={filter}
        onChange={e => setFilter(e.target.value)}
        options={[{ value: '', label: T('كل الفئات') },
          ...cats.rows.map(c => ({ value: c.id, label: c.name }))]} />
    </FormGrid>
    <DataTable emptyText={T("لا مصاريف بعد")} rows={shown} searchable paginable selectable columns={[
      { key: 'category', header: T('الفئة'), render: r => <b>{r.category}</b> },
      { key: 'date', header: T('التاريخ'), render: r => String(r.spent_on).slice(0, 10) },
      { key: 'amount', header: T('المبلغ'), numeric: true,
        render: r => <TintedMoney tone="rest" value={Number(r.amount)} /> },
      { key: 'notes', header: T('ملاحظات'), render: r => r.notes ?? '—' },
    ]} />
    {manage && <Modal title={T("إدارة فئات المصاريف")}
      subtitle={T("فئات معرفة مسبقاً: أضف وحرّر واحذف غير المستعملة")}
      onClose={() => setManage(false)}>
      <FormGrid>
        <TextField label={T("فئة جديدة")} value={newName}
          onChange={e => setNewName(e.target.value)} />
      </FormGrid>
      <Button variant="gold" onClick={() => void addCategory()} icon="plus">{T("إضافة فئة")}</Button>
      <SectionTitle>{T("الفئات الحالية")}</SectionTitle>
      <DataTable emptyText={T("لا فئات بعد")} rows={cats.rows} columns={[
        { key: 'name', header: T('الفئة'), render: c =>
          <TextField label="" value={edits[c.id] ?? c.name}
            onChange={e => setEdits({ ...edits, [c.id]: e.target.value })} /> },
        { key: 'usage', header: T('الاستعمال'), numeric: true,
          render: c => Number(c.usage_count ?? 0) },
        { key: 'act', header: T('إجراءات'), render: c => <>
          <Button size="sm" icon="check" onClick={() => void renameCategory(c)}>{T("حفظ")}</Button>{' '}
          <Button size="sm" icon="trash" onClick={() => void deleteCategory(c)}>{T("حذف")}</Button>
        </> },
      ]} />
    </Modal>}
  </Page>;
}

/* ---------------- Attachments ---------------- */
const fileBaseName = (path?: string | null) =>
  String(path ?? '').split(/[\\/]/).pop() || '—';

/** Attachment preview: image inline, PDF in iframe, anything else opens
    with the Windows default program (demo: info toast, no OS file). */
function AttachmentPreview({ row, onClose }: { row: Row; onClose: () => void }) {
  const toast = useToast();
  const src = usePhotoSrc(row.file_path);
  const name = fileBaseName(row.file_path);
  const openExternal = async () => {
    if (client.mode === 'demo') {
      toast(T('فتح الملف ببرنامج Windows متاح في تطبيق سطح المكتب فقط'), 'err');
      return;
    }
    try { await client.openAttachment(String(row.file_path)); }
    catch (e: any) { toast(errMsg(e), 'err'); }
  };
  return <Modal title={name} onClose={onClose} wide
    actions={<>
      <Button onClick={onClose} icon="x">{T('إغلاق')}</Button>
      {!isImageFile(row.mime_type, name) &&
        <Button variant="gold" icon="file-text" onClick={() => void openExternal()}>
          {T('فتح ببرنامج Windows')}</Button>}
    </>}>
    <div className="gm-muted gm-mb">
      {row.owner_label ?? row.owner_type} · {row.mime_type ?? '—'} ·{' '}
      {fmtFileSize(row.size_bytes)} · {fmtTime(row.created_at)}
      {row.description && row.description !== name ? ` · ${row.description}` : ''}
    </div>
    {isImageFile(row.mime_type, name)
      ? (src ? <img className="gm-attach-preview" src={src} alt={name} />
             : <EmptyState text={T('جارٍ التحميل…')} />)
      : isPdfFile(row.mime_type, name)
        ? (src ? <iframe className="gm-attach-pdf" src={src} title={name} />
               : <EmptyState text={T('جارٍ التحميل…')} />)
        : <div className="gm-attach-file">
            <span className="gm-thumb gm-file-tile__icon">
              <span>{(name.split('.').pop() ?? '').toUpperCase().slice(0, 5)}</span>
            </span>
            <bdi dir="ltr">{name}</bdi>
            <span className="gm-muted">{row.mime_type ?? '—'} · {fmtFileSize(row.size_bytes)}</span>
          </div>}
  </Modal>;
}

export function Attachments() {
  const toast = useToast();
  const [rows, setRows] = useState<Row[]>([]);
  const [total, setTotal] = useState(0);
  const [page, setPage] = useState(1);
  const [pageSize, setPageSize] = useState(25);
  const [search, setSearch] = useState('');
  const [loading, setLoading] = useState(true);
  const [selId, setSelId] = useState<string | null>(null);
  const [preview, setPreview] = useState<Row | null>(null);
  const [gallery, setGallery] = useState<
    { label: string; rows: Row[]; highlightId: string } | null>(null);
  const [ownerQuery, setOwnerQuery] = useState('');
  const [ownerOptions, setOwnerOptions] = useState<
    { kind: string; id: string; label: string }[]>([]);
  const [owner, setOwner] = useState<{ kind: string; id: string; label: string } | null>(null);
  const [desc, setDesc] = useState('');
  const [photos, setPhotos] = useState<PickedPhoto[]>([]);
  const load = useCallback(async () => {
    setLoading(true);
    try {
      const r = await client.call('attachments_page', [page, pageSize, search]);
      setRows(Array.isArray(r?.rows) ? r.rows : []);
      setTotal(Number(r?.total ?? 0));
    } catch (e: any) { toast(errMsg(e), 'err'); setRows([]); setTotal(0); }
    finally { setLoading(false); }
  }, [page, pageSize, search, toast]);
  useEffect(() => { void load(); }, [load]);
  const onSearchChange = useCallback((q: string) => {
    setSearch(prev => { if (prev !== q) setPage(1); return q; });
  }, []);
  // Owner picker: server search only (debounced), never whole views.
  useEffect(() => {
    if (owner && ownerQuery === owner.label) { setOwnerOptions([]); return; }
    if (!ownerQuery.trim()) { setOwnerOptions([]); return; }
    const t = setTimeout(() => {
      client.call('owner_search', [ownerQuery.trim(), 20])
        .then(r => setOwnerOptions(Array.isArray(r) ? r : []))
        .catch(() => setOwnerOptions([]));
    }, 300);
    return () => clearTimeout(t);
  }, [ownerQuery, owner]);
  const save = async () => {
    if (!owner) { toast(T('اختر صاحب المرفق: بطاقة مهمة أو سيارة أو زبون'), 'err'); return; }
    if (photos.length === 0) { toast(T('اختر صورة أو ملفًا'), 'err'); return; }
    try {
      await registerPhotos(photos, owner.kind, owner.id, desc.trim() || null);
      toast(T('سُجّلت المرفقات مع بصمة SHA-256'), 'ok');
      setPhotos([]); setDesc(''); setPage(1); await load();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  const openOwnerGallery = async (clicked: Row) => {
    setSelId(clicked.id);
    const mine = (list: Row[]) => list.filter(r =>
      r.owner_type === clicked.owner_type && String(r.owner_id) === String(clicked.owner_id));
    let owned = mine(rows);
    try {
      for (const q of [String(clicked.owner_id), String(clicked.owner_label ?? '')]) {
        if (!q) continue;
        const r = await client.call('attachments_page', [1, 100, q]);
        const found = mine(Array.isArray(r?.rows) ? r.rows : []);
        if (found.length > owned.length) owned = found;
        if (owned.length > 1) break;
      }
    } catch { /* fall back to current page rows */ }
    if (!owned.some(r => r.id === clicked.id)) owned = [clicked, ...owned];
    setGallery({ label: String(clicked.owner_label ?? clicked.owner_type),
      rows: owned, highlightId: clicked.id });
  };
  const ownerKindLabel = (k: string) => T(
    k === 'customer' ? 'زبون' : k === 'vehicle' ? 'سيارة'
    : k === 'job' ? 'بطاقة مهمة' : 'إصلاح');
  return <Page buttons={[
      { color: '#3B82F6', title: T('تسجيل المرفقات'), icon: 'image', callback: () => void save() },
      { color: '#0EA5E9', title: T('تحديث'), icon: 'refresh', callback: () => void load() },
    ]}
    info={<InfoChip>{T('المرفقات')}: {total}</InfoChip>}>
    <Card>
      <SectionTitle>{T('مرفق جديد')}</SectionTitle>
      <div className="gm-attach-new">
        <div className="gm-attach-new__inputs">
          <div className="gm-field gm-owner-picker">
            <span className="gm-field__label">{T('صاحب المرفق')}</span>
            <input className="gm-input" type="search" value={ownerQuery}
              placeholder={T('ابحث: زبون، سيارة، بطاقة مهمة…')}
              aria-label={T('صاحب المرفق')}
              onChange={e => { setOwnerQuery(e.target.value); setOwner(null); }} />
            {ownerOptions.length > 0 && (
              <span className="gm-owner-picker__list" role="listbox">
                {ownerOptions.map(o => (
                  <button key={`${o.kind}:${o.id}`} type="button" role="option"
                    aria-selected={owner?.id === o.id}
                    onClick={() => { setOwner(o); setOwnerQuery(o.label); setOwnerOptions([]); }}>
                    <Badge tone="info">{ownerKindLabel(o.kind)}</Badge> {o.label}
                  </button>))}
              </span>)}
          </div>
          <TextField label={T('وصف')} placeholder={T('قبل الإصلاح / بعد الإصلاح / فاتورة مورد…')}
            value={desc} onChange={e => setDesc(e.target.value)} />
          <Button variant="gold" onClick={() => void save()} icon="image">
            {T('تسجيل المرفقات')}</Button>
          <span className="gm-muted">{T('أي نوع ملف · حتى 25MB للملف')}</span>
        </div>
        <div className="gm-attach-new__files">
          <PhotoGallery label={T('الملفات المختارة')} photos={photos}
            onChange={setPhotos} acceptAny />
        </div>
      </div>
    </Card>
    <SectionTitle>{T('المرفقات المسجلة')}</SectionTitle>
    <DataTable emptyText={T('لا مرفقات بعد')} rows={rows} searchable paginable
      pageSize={pageSize} selectable loading={loading}
      total={total} page={page} onPageChange={setPage}
      onSearchChange={onSearchChange}
      onPageSizeChange={n => { setPageSize(n); setPage(1); }}
      selectedId={selId} onSelect={r => setSelId(r.id)}
      onRowDoubleClick={r => void openOwnerGallery(r)}
      columns={[
      { key: 'thumb', header: '', sortable: false, render: r =>
          isImageFile(r.mime_type, r.file_path)
            ? <ResolvedPhoto path={r.file_path} alt={fileBaseName(r.file_path)}
                className="gm-attach-thumb" />
            : <span className="gm-attach-thumb gm-file-tile__icon">
                <small>{isPdfFile(r.mime_type, r.file_path) ? 'PDF'
                  : (fileBaseName(r.file_path).split('.').pop() ?? '')
                      .toUpperCase().slice(0, 5)}</small>
              </span> },
      { key: 'file', header: T('الملف'), sortable: false, render: r => <>
          <bdi dir="ltr"><b>{fileBaseName(r.file_path)}</b></bdi>
          {r.description && r.description !== fileBaseName(r.file_path) &&
            <div className="gm-muted">{r.description}</div>}</> },
      { key: 'owner', header: T('الصاحب'), sortable: false,
        render: r => r.owner_label ?? r.owner_type },
      { key: 'type', header: T('النوع'), sortable: false,
        render: r => r.mime_type ?? '—' },
      { key: 'size', header: T('الحجم'), numeric: true, sortable: false,
        render: r => fmtFileSize(r.size_bytes) },
      { key: 'at', header: T('التاريخ'), sortable: false, render: r => fmtTime(r.created_at) },
      { key: 'act', header: '', sortable: false, render: r =>
          <Button size="sm" icon="eye" onClick={() => setPreview(r)}>{T('معاينة')}</Button> },
    ]} />
    {preview && <AttachmentPreview row={preview} onClose={() => setPreview(null)} />}
    {gallery && <Modal xl title={`${T('مرفقات')} — ${gallery.label}`}
      subtitle={T('انقر مرفقًا لمعاينته')}
      onClose={() => setGallery(null)}
      actions={<Button onClick={() => setGallery(null)} icon="x">{T('إغلاق')}</Button>}>
      <div className="gm-gallery">
        {gallery.rows.map(r => (
          <span key={r.id}
            ref={r.id === gallery.highlightId
              ? el => el?.scrollIntoView({ block: 'center', behavior: 'smooth' })
              : undefined}
            className={`gm-thumb-wrap gm-file-tile${r.id === gallery.highlightId ? ' is-highlight' : ''}`}
            title={fileBaseName(r.file_path)}
            onClick={() => setPreview(r)} style={{ cursor: 'pointer' }}>
            {isImageFile(r.mime_type, r.file_path)
              ? <ResolvedPhoto path={r.file_path} alt={fileBaseName(r.file_path)}
                  className="gm-thumb" />
              : <span className="gm-thumb gm-file-tile__icon">
                  <small>{isPdfFile(r.mime_type, r.file_path) ? 'PDF'
                    : (fileBaseName(r.file_path).split('.').pop() ?? '')
                        .toUpperCase().slice(0, 5)}</small>
                </span>}
            <span className="gm-file-tile__meta">
              <bdi dir="ltr">{fileBaseName(r.file_path)}</bdi>
              <small>{fmtFileSize(r.size_bytes)}</small>
            </span>
          </span>))}
      </div>
    </Modal>}
  </Page>;
}

/* ---------------- Reports / system ---------------- */
export function Reports() {
  const dash = useView('dashboard_today');
  const monthly = useView('report_monthly');
  const statements = useView('worker_statements');
  const stock = useView('stock');
  const d = dash.rows[0] ?? {};
  const stockCost = stock.rows.reduce((sum, r) => sum + Number(r.stock_value ?? 0), 0);
  const stockSale = stock.rows.reduce(
    (sum, r) => sum + Number(r.balance ?? 0) * Number(r.sale_price ?? 0), 0);
  const [repTab, setRepTab] = useState<'monthly' | 'workers'>('monthly');
  return <Page buttons={[
      { color: '#3B82F6', title: T('حسب الشهر'), icon: 'bar-chart', active: repTab === 'monthly',
        callback: () => setRepTab('monthly') },
      { color: '#16A34A', title: T('كشوف العمال'), icon: 'users', active: repTab === 'workers',
        callback: () => setRepTab('workers') },
      { separator: true },
      { color: '#374151', title: T('طباعة'), icon: 'printer',
        callback: () => window.print() },
      { color: '#0EA5E9', title: T('تحديث'), icon: 'refresh',
        callback: () => { void dash.reload(); void monthly.reload(); void statements.reload(); void stock.reload(); } },
    ]}
    info={<>
      <InfoChip>Σ {T('نقدي اليوم')}: <Money value={Number(d.cash_in_today ?? 0) - Number(d.cash_out_today ?? 0)} /></InfoChip>
      <InfoChip>{T('قيمة المخزون')}: <Money value={stockCost} /></InfoChip>
    </>}
    infoRight={<InfoChip>{T('ديون لدى الزبائن')}: <Money value={Number(d.customer_debt ?? 0)} /></InfoChip>}>
    <div className="gm-grid">
      <StatCard title={T("نقدي اليوم")} value={Number(d.cash_in_today ?? 0) - Number(d.cash_out_today ?? 0)} currency={T("دج")} />
      <StatCard title={T("ديون لدى الزبائن")} value={Number(d.customer_debt ?? 0)} currency={T("دج")} />
      <StatCard title={T("قيمة المخزون بسعر الشراء")} value={stockCost} currency={T("دج")} />
      <StatCard title={T("قيمة المخزون بسعر البيع")} value={stockSale} currency={T("دج")} />
    </div>
    {repTab === 'monthly' && <>
    <SectionTitle>{T("حسب الشهر: فواتير معتمدة، نقدي، مشتريات، مبيعات وهامشها")}</SectionTitle>
    <DataTable emptyText={T("لا نشاط مسجل بعد")} rows={monthly.rows} searchable paginable columns={[
      { key: 'month', header: T('الشهر'), render: r => String(r.month).slice(0, 7) },
      { key: 'ht', header: T('مفوتر HT'), numeric: true, render: r => <Money value={Number(r.invoiced_ht)} /> },
      { key: 'ttc', header: T('مفوتر TTC'), numeric: true, render: r => <Money value={Number(r.invoiced_ttc)} /> },
      { key: 'in', header: T('نقدي داخل'), numeric: true, render: r => <Money value={Number(r.cash_in)} /> },
      { key: 'out', header: T('نقدي خارج'), numeric: true, render: r => <Money value={Number(r.cash_out)} /> },
      { key: 'pur', header: T('مشتريات'), numeric: true, render: r => <Money value={Number(r.purchases_total)} /> },
      { key: 'sal', header: T('مبيعات HT'), numeric: true, render: r => <Money value={Number(r.sales_total)} /> },
      { key: 'mar', header: T('هامش المبيعات'), numeric: true, render: r => <Money value={Number(r.sales_margin)} /> },
      { key: 'exp', header: T('مصاريف'), numeric: true, render: r => <Money value={Number(r.expenses_total)} /> },
      { key: 'wrk', header: T('أخذه العمال'), numeric: true, render: r => <Money value={Number(r.worker_taken)} /> },
    ]} />
    </>}
    {repTab === 'workers' && <>
    <SectionTitle>{T("كشوف العمال الشهرية المغلقة")}</SectionTitle>
    <DataTable emptyText={T("لا كشوف مغلقة بعد")} rows={statements.rows} searchable paginable selectable columns={[
      { key: 'worker', header: T('العامل'), render: r => <b>{r.worker_name}</b> },
      { key: 'month', header: T('الشهر'), render: r => String(r.month).slice(0, 7) },
      { key: 'base', header: T('الأساسي المستحق'), numeric: true, render: r => <Money value={Number(r.base_amount)} /> },
      { key: 'ot', header: T('إضافية'), numeric: true, render: r => <Money value={Number(r.overtime_amount)} /> },
      { key: 'bon', header: T('مكافآت'), numeric: true, render: r => <Money value={Number(r.bonuses)} /> },
      { key: 'taken', header: T('أخذه'), numeric: true, render: r => <Money value={Number(r.taken)} /> },
      { key: 'rem', header: T('المتبقي'), numeric: true, render: r => <Money value={Number(r.remaining)} /> },
    ]} />
    </>}
  </Page>;
}

/* ---------------- backups / restore / first run ---------------- */
export interface BackupInfo {
  path: string; name?: string; datetime?: string; kind?: string;
  size?: number; schema_version?: number | string;
}
interface RestorePreview {
  path: string; datetime?: string; kind?: string; customers?: number;
  invoices?: number; photos?: number; schema_version?: number | string;
}
const backupKindLabel = (kind?: string) => T(
  kind === 'manual' ? 'يدوي'
    : kind === 'pre_restore' || kind === 'pre-restore' ? 'قبل استرجاع'
    : 'تلقائي');
const fmtSize = (bytes?: number) => {
  const n = Number(bytes);
  if (!Number.isFinite(n) || n < 0) return '—';
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  return `${(n / (1024 * 1024)).toFixed(2)} MB`;
};
const fmtBackupDate = (iso?: string) => {
  if (!iso) return '—';
  const d = new Date(iso);
  return Number.isNaN(d.getTime()) ? String(iso)
    : `‏${pad2(d.getDate())}/${pad2(d.getMonth() + 1)}/${d.getFullYear()} ${pad2(d.getHours())}:${pad2(d.getMinutes())}‏`;
};

/** Admin-password gate, same pattern as Workers: critical actions only,
    reading free, unlock 10 minutes in memory, password never stored. */
function useAdminGate() {
  const toast = useToast();
  const [unlockedUntil, setUnlockedUntil] = useState(0);
  const pendingRef = useRef<(() => void | Promise<void>) | null>(null);
  const [pwOpen, setPwOpen] = useState(false);
  const [pwSet, setPwSet] = useState<boolean | null>(null);
  const [pw, setPw] = useState('');
  const [pw2, setPw2] = useState('');
  const [pwErr, setPwErr] = useState('');
  const requireAdmin = useCallback((action: () => void | Promise<void>) => {
    if (Date.now() < unlockedUntil) { void action(); return; }
    pendingRef.current = action;
    setPw(''); setPw2(''); setPwErr(''); setPwSet(null); setPwOpen(true);
    client.call('admin_password_set', [])
      .then(v => setPwSet(!!v))
      .catch((e: any) => { setPwErr(errMsg(e)); setPwSet(true); });
  }, [unlockedUntil]);
  const submitPassword = async () => {
    try {
      if (pwSet === false) {
        if (pw.length < 4) { setPwErr(T('كلمة السر قصيرة: 4 أحرف على الأقل')); return; }
        if (pw !== pw2) { setPwErr(T('كلمتا السر غير متطابقتين')); return; }
        await client.call('set_admin_password', [null, pw]);
        toast(T('عُيّنت كلمة سر المسؤول'), 'ok');
      } else {
        const ok = await client.call('verify_admin_password', [pw]);
        if (!ok) { setPwErr(T('كلمة سر المسؤول خاطئة')); return; }
      }
      setUnlockedUntil(Date.now() + 10 * 60_000);
      setPwOpen(false); setPw(''); setPw2(''); setPwErr('');
      const pending = pendingRef.current; pendingRef.current = null;
      if (pending) void pending();
    } catch (e: any) {
      const msg = errMsg(e);
      setPwErr(msg.includes('GM_ADMIN_PASSWORD_SHORT')
        ? T('كلمة السر قصيرة: 4 أحرف على الأقل')
        : msg.includes('GM_ADMIN_PASSWORD_WRONG')
          ? T('كلمة سر المسؤول خاطئة') : msg);
    }
  };
  const modal = pwOpen && (
    <Modal title={pwSet === false ? T('تعيين كلمة سر المسؤول') : T('كلمة سر المسؤول')}
      subtitle={pwSet === false
        ? T('أول مرة: عيّن كلمة سر تحمي العمليات الحساسة (إضافة عامل، حضور، إغلاق شهر، مكافآت ودفعات). القراءة تبقى حرة.')
        : T('هذه العملية حساسة وتتطلب كلمة سر المسؤول. يبقى الفتح 10 دقائق.')}
      onClose={() => { setPwOpen(false); pendingRef.current = null; }}
      actions={<>
        <Button onClick={() => { setPwOpen(false); pendingRef.current = null; }} icon="x">{T('إلغاء')}</Button>
        <Button variant="gold" onClick={() => void submitPassword()} icon="unlock"
          disabled={pwSet === null}>{pwSet === false ? T('تعيين وفتح') : T('فتح')}</Button>
      </>}>
      {pwSet === null
        ? <div className="gm-muted">{T('جارٍ التحميل…')}</div>
        : <FormGrid>
          <TextField label={T('كلمة سر المسؤول')} type="password" value={pw}
            autoComplete={pwSet === false ? 'new-password' : 'current-password'}
            onChange={e => setPw(e.target.value)}
            onKeyDown={e => { if (e.key === 'Enter') void submitPassword(); }} />
          {pwSet === false &&
            <TextField label={T('تأكيد كلمة السر')} type="password" value={pw2}
              autoComplete="new-password"
              onChange={e => setPw2(e.target.value)}
              onKeyDown={e => { if (e.key === 'Enter') void submitPassword(); }} />}
        </FormGrid>}
      {pwErr && <div className="gm-mt"><AlertBanner tone="warn">{pwErr}</AlertBanner></div>}
    </Modal>);
  return { requireAdmin, modal };
}

/** Restore flow shared by System and first-run: preview (path null = file
    picker in the shell) -> confirmation -> restore. Execution is admin-gated
    unless gated=false (first run: no admin password exists yet, and the
    restored backup brings its own). */
function useRestoreFlow(onDone: () => void, gated = true) {
  const toast = useToast();
  const gate = useAdminGate();
  const [preview, setPreview] = useState<RestorePreview | null>(null);
  const [busy, setBusy] = useState(false);
  const startRestore = useCallback(async (path: string | null) => {
    if (!window.garage?.previewRestore) {
      toast(T('النسخ الاحتياطي والاسترجاع يتطلبان تطبيق سطح المكتب'), 'err');
      return;
    }
    try {
      const p = await window.garage.previewRestore(path);
      if (p) setPreview(p);
    } catch (e: any) { toast(errMsg(e), 'err'); }
  }, [toast]);
  const doRestore = async () => {
    if (!preview || busy) return;
    setBusy(true);
    try {
      const summary = await window.garage!.restoreBackup!(preview.path);
      setPreview(null);
      toast(typeof summary === 'string' && summary
        ? summary : T('استرُجعت النسخة الاحتياطية بنجاح'), 'ok');
      onDone();
    } catch (e: any) { toast(errMsg(e), 'err'); }
    finally { setBusy(false); }
  };
  const modal = <>
    {preview && (
      <Modal title={T('تأكيد استرجاع النسخة الاحتياطية')} wide
        onClose={() => { if (!busy) setPreview(null); }}
        actions={<>
          <Button onClick={() => setPreview(null)} icon="x" disabled={busy}>{T('إلغاء')}</Button>
          <Button variant="danger" disabled={busy}
            onClick={() => gated ? gate.requireAdmin(doRestore) : void doRestore()}>
            {busy ? T('جارٍ الاسترجاع…') : T('استرجاع واستبدال البيانات الحالية')}</Button>
        </>}>
        <InfoRow label={T('تاريخ النسخة')}>{fmtBackupDate(preview.datetime)}</InfoRow>
        <InfoRow label={T('النوع')}>{backupKindLabel(preview.kind)}</InfoRow>
        <InfoRow label={T('الزبائن')}>{preview.customers ?? '—'}</InfoRow>
        <InfoRow label={T('الفواتير')}>{preview.invoices ?? '—'}</InfoRow>
        <InfoRow label={T('الصور')}>{preview.photos ?? '—'}</InfoRow>
        <InfoRow label={T('إصدار القاعدة')}>{preview.schema_version ?? '—'}</InfoRow>
        <InfoRow label={T('المسار')}>
          <span dir="ltr" className="gm-muted">{preview.path}</span></InfoRow>
        <div className="gm-mt">
          <AlertBanner tone="warn">
            {T('سيُستبدل محتوى قاعدة البيانات الحالي بهذه النسخة. تُحفظ نسخة أمان من الحالة الحالية قبل الاسترجاع. تنبيه: كلمة سر المسؤول تسافر داخل النسخة، فبعد الاسترجاع تصبح كلمة السر هي التي كانت وقت أخذ النسخة.')}
          </AlertBanner>
        </div>
      </Modal>)}
    {gate.modal}
  </>;
  return { startRestore, modal };
}

/** First-run setup: shown once until settings.setup_done, no skip except
    restoring a backup instead. */
export function FirstRunSetup({ settings, onDone }: {
  settings: Row; onDone: () => void;
}) {
  const toast = useToast();
  const { lang, setLang } = useI18n();
  const restore = useRestoreFlow(() => window.location.reload(), false);
  const [logo, setLogo] = useState<string | null>(settings.logo_data ?? null);
  const [pwSet, setPwSet] = useState<boolean | null>(null);
  const [form, setForm] = useState({
    workshop_name: settings.workshop_name ?? '', rc: settings.rc ?? '',
    nif: settings.nif ?? '', nis: settings.nis ?? '',
    tva_services: String(settings.tva_services ?? 0),
    tva_goods: String(settings.tva_goods ?? 0),
    backup_destination: settings.backup_destination ?? '',
    backup_keep: String(settings.backup_keep ?? 14),
    work_days_per_week: String(settings.work_days_per_week ?? 6),
    work_start: String(settings.work_start ?? '08:00').slice(0, 5),
    work_end: String(settings.work_end ?? '16:00').slice(0, 5),
    late_coeff: String(settings.late_coeff ?? 1.25),
    overtime_coeff: String(settings.overtime_coeff ?? 1.25),
    tolerance_minutes: String(settings.tolerance_minutes ?? 15),
    pw: '', pw2: '',
  });
  useEffect(() => {
    client.call('admin_password_set', [])
      .then(v => setPwSet(!!v)).catch(() => setPwSet(true));
  }, []);
  const set = (k: string) => (e: any) => setForm({ ...form, [k]: e.target.value });
  const save = async () => {
    if (!form.workshop_name.trim()) {
      toast(T('اسم الورشة مطلوب'), 'err'); return;
    }
    if (pwSet === false) {
      if (form.pw.length < 4) {
        toast(T('كلمة السر قصيرة: 4 أحرف على الأقل'), 'err'); return;
      }
      if (form.pw !== form.pw2) {
        toast(T('كلمتا السر غير متطابقتين'), 'err'); return;
      }
    }
    try {
      if (pwSet === false) await client.call('set_admin_password', [null, form.pw]);
      await client.call('update_settings', [{
        workshop_name: form.workshop_name.trim(),
        rc: form.rc.trim() || null, nif: form.nif.trim() || null,
        nis: form.nis.trim() || null,
        tva_services: Number(form.tva_services) || 0,
        tva_goods: Number(form.tva_goods) || 0,
        backup_destination: form.backup_destination.trim() || null,
        backup_keep: Number(form.backup_keep) || 14,
        work_days_per_week: Number(form.work_days_per_week) || 6,
        work_start: form.work_start || '08:00',
        work_end: form.work_end || '16:00',
        late_coeff: Number(form.late_coeff) || 0,
        overtime_coeff: Number(form.overtime_coeff) || 0,
        tolerance_minutes: Number(form.tolerance_minutes) || 0,
        logo_data: logo, setup_done: true,
      }]);
      toast(T('حُفظت إعدادات الورشة، مرحباً بك'), 'ok');
      onDone();
    } catch (e: any) { toast(errMsg(e), 'err'); }
  };
  return (
    <div style={{ maxWidth: 980, margin: '24px auto', padding: '0 16px' }}>
      <PageHeader keep title={T('إعداد الورشة لأول مرة')}
        subtitle={T('املأ معلومات الورشة وإعدادات العمل، أو استرجع نسخة احتياطية موجودة بدلاً من ذلك')} />
      <Card title={T('معلومات الورشة')}>
        <FormGrid>
          <TextField label={T('اسم الورشة')} value={form.workshop_name}
            onChange={set('workshop_name')} />
          <SelectField label={T('اللغة')} value={lang}
            onChange={e => setLang(e.target.value as 'ar' | 'fr')}
            options={[{ value: 'ar', label: 'العربية' },
                      { value: 'fr', label: 'Français' }]} />
          <TextField label="RC" value={form.rc} onChange={set('rc')} />
          <TextField label="NIF" value={form.nif} onChange={set('nif')} />
          <TextField label="NIS" value={form.nis} onChange={set('nis')} />
          <NumberField label={T('TVA الخدمات %')} value={form.tva_services}
            onChange={set('tva_services')} />
          <NumberField label={T('TVA السلع %')} value={form.tva_goods}
            onChange={set('tva_goods')} />
        </FormGrid>
        <div className="gm-mt gm-actions">
          {logo && <img src={logo} alt={T('شعار الورشة')}
            style={{ maxHeight: 56, objectFit: 'contain' }} />}
          <label className="gm-btn gm-btn--sm" style={{ cursor: 'pointer' }}>
            {logo ? T('استبدال الشعار') : T('رفع الشعار')}
            <input type="file" accept="image/png,image/jpeg,image/svg+xml,.png,.jpg,.jpeg,.svg"
              style={{ display: 'none' }}
              onChange={async e => {
                const file = e.target.files?.[0];
                e.target.value = '';
                if (!file) return;
                if (!['image/png', 'image/jpeg', 'image/svg+xml'].includes(file.type)) {
                  toast(T('صيغة الشعار يجب أن تكون PNG أو JPG أو SVG'), 'err'); return;
                }
                if (file.size > 2 * 1024 * 1024) {
                  toast(T('حجم الشعار أكبر من 2MB'), 'err'); return;
                }
                const reader = new FileReader();
                reader.onload = () => setLogo(String(reader.result));
                reader.readAsDataURL(file);
              }} />
          </label>
          {logo && <Button size="sm" variant="danger" icon="trash"
            onClick={() => setLogo(null)}>{T('حذف الشعار')}</Button>}
        </div>
      </Card>
      <div className="gm-mt">
        <Card title={T('حساب الرواتب')}>
          <FormGrid>
            <NumberField label={T('أيام العمل في الأسبوع')}
              value={form.work_days_per_week} min="1" max="7" step="1"
              onChange={set('work_days_per_week')} />
            <TimeField label={T('بدء العمل')} value={form.work_start}
              onChange={set('work_start')} />
            <TimeField label={T('انتهاء العمل')} value={form.work_end}
              onChange={set('work_end')} />
            <NumberField label={T('معامل التأخر')} value={form.late_coeff}
              step="0.05" min="0" onChange={set('late_coeff')} />
            <NumberField label={T('معامل الإضافية')} value={form.overtime_coeff}
              step="0.05" min="0" onChange={set('overtime_coeff')} />
            <NumberField label={T('دقائق السماح ±')} value={form.tolerance_minutes}
              min="0" step="1" onChange={set('tolerance_minutes')} />
          </FormGrid>
        </Card>
      </div>
      <div className="gm-mt">
        <Card title={T('النسخ الاحتياطي وكلمة سر المسؤول')}>
          <FormGrid>
            <TextField label={T('وجهة النسخ الاحتياطي')} placeholder="D:\GarageBackup"
              value={form.backup_destination} onChange={set('backup_destination')} />
            <NumberField label={T('عدد النسخ المحتفظ بها')} value={form.backup_keep}
              onChange={set('backup_keep')} />
            {pwSet === false && <>
              <TextField label={T('كلمة سر المسؤول')} type="password" value={form.pw}
                autoComplete="new-password" onChange={set('pw')} />
              <TextField label={T('تأكيد كلمة السر')} type="password" value={form.pw2}
                autoComplete="new-password" onChange={set('pw2')} />
            </>}
          </FormGrid>
          {pwSet === true &&
            <div className="gm-muted gm-mt">{T('كلمة سر المسؤول معيّنة أصلاً')}</div>}
        </Card>
      </div>
      <div className="gm-actions gm-actions--mt">
        <Button variant="gold" icon="check" onClick={() => void save()}>
          {T('حفظ وبدء العمل')}</Button>
        <Button icon="refresh" onClick={() => void restore.startRestore(null)}>
          {T('استرجاع نسخة احتياطية بدلاً من ذلك')}</Button>
      </div>
      {restore.modal}
    </div>
  );
}



/** Theme chooser (Settings): design style + colour palette, live preview,
    applied immediately app-wide, persisted in localStorage. */
function ThemeChooser() {
  const [theme, setTheme] = useState(getTheme);
  const [density, setDensity] = useState<UiDensity>(getDensity);
  const [ui, setUi] = useState<UiInterface>(getInterface);
  const [gestures, setGestures] = useState<boolean>(getGestures);
  const pick = (style: ThemeStyle, palette: ThemePalette) => {
    applyTheme(style, palette);
    setTheme({ style, palette });
  };
  const pickDensity = (d: UiDensity) => {
    applyDensity(d);
    setDensity(d);
  };
  const pickInterface = (v: UiInterface) => {
    applyInterface(v);
    setUi(v);
  };
  const pickGestures = (on: boolean) => {
    applyGestures(on);
    setGestures(on);
  };
  return (
    <Card title={T('المظهر')}>
      <div className="gm-theme-label">{T('أسلوب الواجهة')}</div>
      <div className="gm-theme-styles" role="radiogroup" aria-label={T('أسلوب الواجهة')}>
        {UI_INTERFACES.map(o => (
          <button key={o.value} type="button" role="radio"
            aria-checked={ui === o.value}
            className={`gm-theme-style gm-density-option gm-interface-option is-${o.value}${ui === o.value ? ' is-on' : ''}`}
            onClick={() => pickInterface(o.value)}>
            <span className="gm-density-preview" aria-hidden><i /><i /></span>
            <b>{T(o.label)}</b>
            <span className="gm-density-hint">{T(o.hint)}</span>
          </button>
        ))}
      </div>
      <div className="gm-theme-label">{T('أسلوب التصميم')}</div>
      <div className="gm-theme-styles" role="radiogroup" aria-label={T('أسلوب التصميم')}>
        {THEME_STYLES.map(t => (
          <button key={t.value} type="button" role="radio"
            aria-checked={theme.style === t.value}
            className={`gm-theme-style is-${t.value}${theme.style === t.value ? ' is-on' : ''}`}
            onClick={() => pick(t.value, theme.palette)}>
            <span className="gm-theme-style__bar" aria-hidden />
            <span className="gm-theme-style__body" aria-hidden>
              <i /><i /><i />
            </span>
            <b>{T(t.label)}</b>
          </button>
        ))}
      </div>
      <div className="gm-theme-label">{T('لوحة الألوان')}</div>
      <div className="gm-theme-palettes" role="radiogroup" aria-label={T('لوحة الألوان')}>
        {THEME_PALETTES.map(t => (
          <button key={t.value} type="button" role="radio"
            aria-checked={theme.palette === t.value}
            className={`gm-theme-palette${theme.palette === t.value ? ' is-on' : ''}`}
            onClick={() => pick(theme.style, t.value)}>
            <span className="gm-theme-palette__swatch" style={{ background: t.swatch }} aria-hidden />
            <b>{T(t.label)}</b>
          </button>
        ))}
      </div>
      <div className="gm-theme-label">{T('كثافة الواجهة')}</div>
      <div className="gm-theme-styles" role="radiogroup" aria-label={T('كثافة الواجهة')}>
        {UI_DENSITIES.map(d => (
          <button key={d.value} type="button" role="radio"
            aria-checked={density === d.value}
            className={`gm-theme-style gm-density-option is-${d.value}${density === d.value ? ' is-on' : ''}`}
            onClick={() => pickDensity(d.value)}>
            <span className="gm-density-preview" aria-hidden><i /><i /></span>
            <b>{T(d.label)}</b>
            <span className="gm-density-hint">{T(d.hint)}</span>
          </button>
        ))}
      </div>
      <div className="gm-theme-label">{T('إيماءات اللمس')}</div>
      <div className="gm-theme-styles" role="radiogroup" aria-label={T('إيماءات اللمس')}>
        {[
          { value: true, label: 'مفعّلة', hint: 'سحب النافذة للإغلاق ومسح التبويبات والإشعارات' },
          { value: false, label: 'معطّلة', hint: 'أزرار فقط، بلا سحب ولا مسح' },
        ].map(o => (
          <button key={String(o.value)} type="button" role="radio"
            aria-checked={gestures === o.value}
            className={`gm-theme-style gm-density-option${gestures === o.value ? ' is-on' : ''}`}
            onClick={() => pickGestures(o.value)}>
            <span className="gm-density-preview" aria-hidden><i /><i /></span>
            <b>{T(o.label)}</b>
            <span className="gm-density-hint">{T(o.hint)}</span>
          </button>
        ))}
      </div>
      <div className="gm-muted">{T('يُطبق فوراً على التطبيق كله ويُحفظ على هذا الجهاز')}</div>
    </Card>
  );
}

/** Hidden database connection card: revealed in Settings by Ctrl+Shift+D
 * or tapping the workshop logo/name 5 times quickly. */
function DbConnectCard() {
  const toast = useToast();
  const gate = useAdminGate();
  const [seedConfirm, setSeedConfirm] = useState<'seed' | 'wipe' | null>(null);
  const [seedBusy, setSeedBusy] = useState(false);
  const runSeed = async (kind: 'seed' | 'wipe') => {
    if (seedBusy) return;
    setSeedBusy(true);
    try {
      const counts = kind === 'seed'
        ? await client.call('seed_big_dataset', [1, true])
        : await client.call('wipe_seed_data', [true]);
      const text = counts && typeof counts === 'object'
        ? Object.entries(counts).map(([k, v]) => `${k}: ${v}`).join(' · ')
        : String(counts ?? '');
      toast(kind === 'seed'
        ? T('زُرعت بيانات الاختبار: {0}', text)
        : T('مُسحت بيانات الاختبار: {0}', text), 'ok');
    } catch (e: any) {
      toast(errMsg(e).includes('GM_SEED_CONFIRM')
        ? T('يلزم تأكيد صريح قبل زرع أو مسح بيانات الاختبار') : errMsg(e), 'err');
    } finally { setSeedBusy(false); }
  };
  const copy = (v: string) => {
    void navigator.clipboard?.writeText(v)
      .then(() => toast(T('نُسخ'), 'ok')).catch(() => {});
  };
  const fields: [string, string][] = [
    ['Host', '127.0.0.1'], ['Port', '55432'],
    ['Database', 'garage_manager'], ['Username', 'garage_owner'],
  ];
  return <div className="gm-mt"><Card title={T('الاتصال بقاعدة البيانات (pgAdmin)')}>
    <AlertBanner tone="warn">{T('تحذير: حساب garage_owner له صلاحية كاملة على القاعدة. عدّل بحذر، وخذ نسخة احتياطية قبل أي تغيير.')}</AlertBanner>
    <div className="gm-mt">
      {fields.map(([k, v]) => <InfoRow key={k} label={k}>
        <span dir="ltr"><b>{v}</b></span>{' '}
        <Button size="sm" icon="copy" onClick={() => copy(v)}>{T('نسخ')}</Button>
      </InfoRow>)}
      <InfoRow label="Password">
        {T('افتح الملف التالي وانسخ قيمة owner:')}{' '}
        <span dir="ltr"><b>%APPDATA%\com.konix.warshati\db-secret.json</b></span>{' '}
        <Button size="sm" icon="copy"
          onClick={() => copy('%APPDATA%\\com.konix.warshati\\db-secret.json')}>{T('نسخ')}</Button>
      </InfoRow>
    </div>
    <ol className="gm-mt" style={{ lineHeight: 2 }}>
      <li>{T('ثبّت pgAdmin من الزر أسفل، وشغّل KoniX Warshati واتركه مفتوحاً: القاعدة تعمل فقط أثناء تشغيله.')}</li>
      <li>{T('في pgAdmin اختر Add New Server، وفي تبويب Connection أدخل القيم أعلاه وكلمة السر من الملف.')}</li>
      <li>{T('احفظ واتصل: الجداول تحت Schemas ثم app، والعروض تحت ui، واكتب SQL من Query Tool.')}</li>
      <li>{T('إن لم يتصل، فالمنفذ 55432 كان مشغولاً عند بدء التطبيق فاختار منفذاً حراً آخر: أغلق النسخ القديمة وأعد تشغيل التطبيق أولاً، أو اعرف المنفذ الحقيقي بأمر PowerShell التالي:')}
        <div dir="ltr" style={{ fontFamily: 'monospace', fontSize: 12, background: '#0f172a', color: '#e2e8f0', borderRadius: 8, padding: '8px 10px', marginTop: 6, overflowX: 'auto', whiteSpace: 'nowrap' }}>
          {"Get-NetTCPConnection -State Listen | Where-Object { (Get-Process -Id $_.OwningProcess).ProcessName -match 'postgres' } | Select LocalPort"}
        </div>
        <Button size="sm" icon="copy" onClick={() => copy("Get-NetTCPConnection -State Listen | Where-Object { (Get-Process -Id $_.OwningProcess).ProcessName -match 'postgres' } | Select LocalPort")}>{T('نسخ الأمر')}</Button>
      </li>
      <li>{T('حساب garage_ui محدود الصلاحيات (واجهة التطبيق فقط)، وكلمة سره قيمة ui في نفس الملف.')}</li>
    </ol>
    <div className="gm-actions gm-actions--mt">
      <Button variant="gold" icon="download" onClick={() =>
        window.open('https://www.pgadmin.org/download/pgadmin-4-windows/', '_blank')}>
        {T('تنزيل أحدث pgAdmin لنظام Windows')}</Button>
    </div>
    <div className="gm-mt">
      <SectionTitle>{T('بيانات اختبار كبيرة')}</SectionTitle>
      <div className="gm-muted gm-mb">
        {T('لاختبار الأداء فقط: الزرع يملأ قاعدة البيانات الحالية ببيانات اختبار، والمسح يحذف بيانات الاختبار وحدها. لا يعمل أيٌّ منهما تلقائياً.')}
      </div>
      <div className="gm-actions">
        <Button icon="package" disabled={seedBusy}
          onClick={() => setSeedConfirm('seed')}>
          {seedBusy ? T('جارٍ التنفيذ…') : T('زرع بيانات اختبار كبيرة')}</Button>
        <Button variant="danger" icon="trash" disabled={seedBusy}
          onClick={() => setSeedConfirm('wipe')}>
          {seedBusy ? T('جارٍ التنفيذ…') : T('مسح بيانات الاختبار')}</Button>
      </div>
    </div>
    {seedConfirm && <ConfirmDialog danger={seedConfirm === 'wipe'}
      title={seedConfirm === 'seed'
        ? T('زرع بيانات اختبار كبيرة') : T('مسح بيانات الاختبار')}
      body={seedConfirm === 'seed'
        ? T('تحذير: سيُملأ قاعدة البيانات الحالية ببيانات اختبار كبيرة (نحو 2000 زبون، 1200 قطعة، 1500 إصلاح…). قد يستغرق وقتاً. هل تتابع؟')
        : T('تحذير: ستُحذف بيانات الاختبار من قاعدة البيانات الحالية. هل تتابع؟')}
      confirmLabel={T('نعم، تابع')} cancelLabel={T('إلغاء')}
      onCancel={() => setSeedConfirm(null)}
      onConfirm={() => {
        const kind = seedConfirm; setSeedConfirm(null);
        gate.requireAdmin(() => runSeed(kind));
      }} />}
    {gate.modal}
  </Card></div>;
}

/** Audit log in plain words: every event becomes a readable sentence
    (what happened, on what, with the useful numbers), grouped by day,
    searchable. Presentation only — what is logged never changes.
    Raw codes, UUIDs and JSON payloads are never shown. */
const AUDIT_EVENTS: Record<string, string> = {
  'admin.password_set': 'عُيّنت كلمة سر المسؤول',
  'appointment.created': 'أُنشئ موعد جديد',
  'appointment.postponed': 'أُجّل موعد',
  'appointment.status': 'تغيّرت حالة موعد',
  'attachment.registered': 'سُجّل مرفق',
  'customer.created': 'أُضيف زبون جديد',
  'customer.payment_recorded': 'سُجّلت دفعة من زبون',
  'customer.updated': 'عُدّلت بيانات زبون',
  'day.closed': 'أُغلق اليوم',
  'day.reopened': 'أُعيد افتتاح اليوم',
  'seed.created': 'زُرعت بيانات اختبار كبيرة',
  'seed.wiped': 'مُسحت بيانات الاختبار',
  'expense.recorded': 'سُجّلت مصروفات',
  'expense_category.deleted': 'حُذفت فئة مصروفات',
  'expense_category.upserted': 'حُفظت فئة مصروفات',
  'invoice.approved': 'اعتُمدت فاتورة',
  'invoice.credited': 'صُحّحت فاتورة بإشعار دائن',
  'invoice.draft_created': 'أُنشئت مسودة فاتورة',
  'invoice.reopened': 'أُعيد فتح فاتورة',
  'job.created': 'فُتحت بطاقة مهمة',
  'job.status': 'تغيّرت حالة بطاقة مهمة',
  'product.created': 'أُضيفت قطعة جديدة',
  'product.updated': 'عُدّلت قطعة',
  'purchase.recorded': 'سُجّلت فاتورة شراء',
  'purchase.updated': 'عُدّلت فاتورة شراء',
  'sale.recorded': 'سُجّلت فاتورة بيع',
  'sale.updated': 'عُدّلت فاتورة بيع',
  'service.created': 'أُضيفت خدمة جديدة',
  'service.updated': 'عُدّلت خدمة',
  'settings.updated': 'عُدّلت إعدادات الورشة',
  'stock.adjusted': 'عُدّل مخزون قطعة',
  'stock.cost_repriced': 'أُعيد تسعير تكلفة قطعة',
  'stock.returned': 'أُرجعت قطعة إلى المخزون',
  'supplier.created': 'أُضيف مورّد جديد',
  'supplier.payment_recorded': 'سُجّلت دفعة لمورّد',
  'supplier.updated': 'عُدّلت بيانات مورّد',
  'vehicle.created': 'أُضيفت سيارة جديدة',
  'vehicle.photo_added': 'أُضيفت صورة سيارة',
  'vehicle.photo_deleted': 'حُذفت صورة سيارة',
  'vehicle.updated': 'عُدّلت بيانات سيارة',
  'work_order.part_install_status': 'تغيّرت حالة تركيب قطعة',
  'work_order.product_added': 'أُضيفت قطعة إلى أمر إصلاح',
  'work_order.product_deleted': 'حُذفت قطعة من أمر إصلاح',
  'work_order.product_updated': 'عُدّلت قطعة في أمر إصلاح',
  'work_order.reopened': 'استُؤنف أمر إصلاح',
  'work_order.service_added': 'أُضيفت خدمة إلى أمر إصلاح',
  'work_order.service_deleted': 'حُذفت خدمة من أمر إصلاح',
  'work_order.service_updated': 'عُدّلت خدمة في أمر إصلاح',
  'work_order.started': 'بدأ أمر إصلاح',
  'work_order.status': 'تغيّرت حالة أمر إصلاح',
  'work_order.workers_assigned': 'عُيّن عمال لأمر إصلاح',
  'worker.attendance_set': 'سُجّل حضور عامل',
  'worker.bonus_earned': 'سُجّلت مكافأة عامل',
  'worker.created': 'أُضيف عامل جديد',
  'worker.money_taken': 'أخذ عامل مبلغاً',
  'worker.month_closed': 'أُغلق شهر عامل',
  'worker.pay_rate_set': 'حُدّد أجر عامل',
  'worker.updated': 'عُدّلت بيانات عامل',
};
const AUDIT_ENTITIES: Record<string, string> = {
  customer: 'زبون', vehicle: 'سيارة', work_order: 'أمر إصلاح', job: 'بطاقة مهمة',
  invoice: 'فاتورة', appointment: 'موعد', product: 'قطعة', service: 'خدمة',
  supplier: 'مورّد', worker: 'عامل', purchase: 'شراء', sale: 'بيع',
  expense: 'مصروفات', settings: 'الإعدادات', attachment: 'مرفق',
};
const auditMoney = (v: unknown) =>
  `${Number(v).toLocaleString('fr-DZ', { maximumFractionDigits: 2 })} ${T('دج')}`;
/** Useful payload facts as readable fragments; ids and raw JSON dropped. */
function auditDetails(r: Row): string[] {
  const p = (r.payload ?? {}) as Record<string, any>;
  const out: string[] = [];
  if (p.name) out.push(String(p.name));
  if (p.description && p.description !== p.name) out.push(String(p.description));
  if (p.plate) out.push(`${T('اللوحة')} ${p.plate}`);
  if (p.number != null)
    out.push(p.year != null ? `${T('رقم')} ${p.year}/${p.number}` : `${T('رقم')} ${p.number}`);
  if (p.category) out.push(String(p.category));
  if (p.amount != null) out.push(auditMoney(p.amount));
  if (p.total != null) out.push(`${T('المجموع')} ${auditMoney(p.total)}`);
  if (p.total_ttc != null) out.push(`${T('المجموع')} ${auditMoney(p.total_ttc)}`);
  if (p.price != null && p.amount == null && p.total == null)
    out.push(auditMoney(p.price));
  if (p.qty != null) out.push(`${T('الكمية')} ${p.qty}`);
  if (p.delta != null) out.push(`${T('التغيير')} ${Number(p.delta) > 0 ? '+' : ''}${p.delta}`);
  if (p.balance != null) out.push(`${T('المخزون الآن')} ${p.balance}`);
  if (p.phone) out.push(String(p.phone));
  if (p.starts_at) out.push(fmtTime(String(p.starts_at)));
  if (p.new && typeof p.new === 'string' && STATUS_AR[p.new])
    out.push(`${T('الحالة الآن')}: ${st(p.new)}`);
  if (p.status && STATUS_AR[p.status]) out.push(st(p.status));
  if (p.reason) out.push(String(p.reason));
  if (p.method) out.push(T(p.method === 'cash' ? 'نقداً' : String(p.method)));
  if (p.kind) out.push(T(p.kind === 'advance' ? 'سلفة' : String(p.kind)));
  if (p.month) out.push(String(p.month).slice(0, 7));
  if (Array.isArray(p.items)) out.push(`${p.items.length} ${T('بنود')}`);
  if (p.date) out.push(String(p.date).slice(0, 10));
  if (p.workers != null) out.push(`${p.workers} ${T('عامل')}`);
  for (const k of ['customers', 'vehicles', 'products', 'jobs', 'repairs', 'attachments'])
    if (p[k] != null) out.push(`${T(k === 'customers' ? 'زبائن' : k === 'vehicles' ? 'سيارات'
      : k === 'products' ? 'قطع' : k === 'attachments' ? 'مرفقات' : 'إصلاحات')} ${p[k]}`);
  return out;
}
function auditSentence(r: Row): string {
  const label = AUDIT_EVENTS[String(r.event_type)];
  if (label) return T(label);
  const entity = AUDIT_ENTITIES[String(r.entity_type)];
  return entity ? T(entity) : String(r.event_type ?? '').replace(/[._]/g, ' ');
}
function auditDayLabel(iso: string): string {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '—';
  const day = (x: Date) => `${x.getFullYear()}-${x.getMonth()}-${x.getDate()}`;
  const today = new Date();
  const yesterday = new Date(today.getTime() - 86400000);
  if (day(d) === day(today)) return T('اليوم');
  if (day(d) === day(yesterday)) return T('أمس');
  return d.toLocaleDateString(isFr() ? 'fr-FR' : 'ar-DZ',
    { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' });
}
const auditClock = (iso: string) => {
  const d = new Date(iso);
  return Number.isNaN(d.getTime()) ? '—'
    : `⁦${pad2(d.getHours())}:${pad2(d.getMinutes())}⁩`;
};
/** Server-paged audit log: loaded only when the audit tab opens,
    one page at a time (audit_trail_page), debounced server search. */
function AuditLog() {
  const toast = useToast();
  const [rows, setRows] = useState<Row[]>([]);
  const [total, setTotal] = useState(0);
  const [page, setPage] = useState(1);
  const [pageSize, setPageSize] = useState(25);
  const [search, setSearch] = useState('');
  const [loading, setLoading] = useState(true);
  useEffect(() => {
    let alive = true;
    setLoading(true);
    client.call('audit_trail_page', [page, pageSize, search])
      .then(r => {
        if (!alive) return;
        setRows(Array.isArray(r?.rows) ? r.rows : []);
        setTotal(Number(r?.total ?? 0));
      })
      .catch((e: any) => { if (alive) { toast(errMsg(e), 'err'); setRows([]); setTotal(0); } })
      .finally(() => { if (alive) setLoading(false); });
    return () => { alive = false; };
  }, [page, pageSize, search, toast]);
  const onSearchChange = useCallback((q: string) => {
    setSearch(prev => { if (prev !== q) setPage(1); return q; });
  }, []);
  return (
    <DataTable emptyText={T('لا أحداث بعد')} rows={rows} searchable paginable
      pageSize={pageSize} loading={loading}
      total={total} page={page} onPageChange={setPage}
      onSearchChange={onSearchChange}
      onPageSizeChange={n => { setPageSize(n); setPage(1); }}
      columns={[
        { key: 'at', header: T('التاريخ والوقت'), sortable: false, render: r => <>
            <div>{auditDayLabel(String(r.created_at ?? ''))}</div>
            <span className="gm-muted">{auditClock(String(r.created_at ?? ''))}</span></> },
        { key: 'what', header: T('الحدث'), sortable: false,
          render: r => <b>{auditSentence(r)}</b> },
        { key: 'details', header: T('التفاصيل'), sortable: false,
          render: r => auditDetails(r).join(' · ') || '—' },
        { key: 'seq', header: '#', numeric: true, sortable: false,
          render: r => r.seq ?? '—' },
      ]} />
  );
}

export function System() {
  const toast = useToast();
  const [tab, setTab] = useState<'backup' | 'settings' | 'theme' | 'audit'>('backup');
  const settingsView = useView('settings');
  const [form, setForm] = useState<Record<string, string> | null>(null);
  // Reload the form whenever the settings view reloads (e.g. after saving),
  // not only the first time, so cleared/changed values are reflected.
  useEffect(() => {
    const r = settingsView.rows[0];
    if (r) setForm({
      workshop_name: r.workshop_name ?? '', rc: r.rc ?? '', nif: r.nif ?? '', nis: r.nis ?? '',
      tva_services: String(r.tva_services ?? 0), tva_goods: String(r.tva_goods ?? 0),
      backup_destination: r.backup_destination ?? '', backup_keep: String(r.backup_keep ?? 14),
      work_days_per_week: String(r.work_days_per_week ?? 6),
      work_start: String(r.work_start ?? '08:00').slice(0, 5),
      work_end: String(r.work_end ?? '17:00').slice(0, 5),
      late_coeff: String(r.late_coeff ?? 1.25),
      overtime_coeff: String(r.overtime_coeff ?? 1.25),
      tolerance_minutes: String(r.tolerance_minutes ?? 15),
    });
  }, [settingsView.rows]);
  const [verify, setVerify] = useState<string | null>(null);
  const gate = useAdminGate();
  const [backups, setBackups] = useState<BackupInfo[]>([]);
  const [deleteFor, setDeleteFor] = useState<BackupInfo | null>(null);
  const hasBridge = !!window.garage?.listBackups;
  const loadBackups = useCallback(async () => {
    if (!window.garage?.listBackups) { setBackups([]); return; }
    try { setBackups(await window.garage.listBackups()); }
    catch (e: any) { toast(errMsg(e), 'err'); }
  }, [toast]);
  useEffect(() => { if (tab === 'backup') void loadBackups(); }, [tab, loadBackups]);
  const restore = useRestoreFlow(() => { void loadBackups(); void settingsView.reload(); });
  // Admin password create/change (settings tab)
  const [adminPwSet, setAdminPwSet] = useState<boolean | null>(null);
  const [adminForm, setAdminForm] = useState({ current: '', next: '', confirm: '' });
  const [adminErr, setAdminErr] = useState('');
  const [showDbCard, setShowDbCard] = useState(false);
  const logoTaps = useRef<number[]>([]);
  useEffect(() => {
    if (tab !== 'settings') return;
    const onKey = (e: KeyboardEvent) => {
      if (e.ctrlKey && e.shiftKey && e.code === 'KeyD') {
        e.preventDefault(); setShowDbCard(v => !v);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [tab]);
  const tapLogo = () => {
    const now = Date.now();
    logoTaps.current = [...logoTaps.current.filter(t => now - t < 2000), now];
    if (logoTaps.current.length >= 5) {
      logoTaps.current = []; setShowDbCard(v => !v);
    }
  };
  useEffect(() => {
    if (tab !== 'settings') return;
    client.call('admin_password_set', [])
      .then(v => setAdminPwSet(!!v)).catch(() => setAdminPwSet(null));
  }, [tab]);
  const saveAdminPassword = async () => {
    setAdminErr('');
    if (adminForm.next.length < 4) {
      setAdminErr(T('كلمة السر قصيرة: 4 أحرف على الأقل')); return;
    }
    if (adminForm.next !== adminForm.confirm) {
      setAdminErr(T('كلمتا السر غير متطابقتين')); return;
    }
    try {
      await client.call('set_admin_password',
        [adminPwSet ? adminForm.current : null, adminForm.next]);
      toast(adminPwSet ? T('غُيّرت كلمة سر المسؤول') : T('عُيّنت كلمة سر المسؤول'), 'ok');
      setAdminPwSet(true);
      setAdminForm({ current: '', next: '', confirm: '' });
    } catch (e: any) {
      const msg = errMsg(e);
      setAdminErr(msg.includes('GM_ADMIN_PASSWORD_WRONG')
        ? T('كلمة سر المسؤول الحالية خاطئة')
        : msg.includes('GM_ADMIN_PASSWORD_SHORT')
          ? T('كلمة السر قصيرة: 4 أحرف على الأقل') : msg);
    }
  };
  return <Page buttons={[
      { color: '#64748B', title: T('الإعدادات'), icon: 'sliders', active: tab === 'settings',
        callback: () => setTab('settings') },
      { color: '#16A34A', title: T('النسخ الاحتياطية'), icon: 'package', active: tab === 'backup',
        badge: backups.length, callback: () => setTab('backup') },
      { color: '#F59E0B', title: T('المظهر'), icon: 'eye', active: tab === 'theme',
        callback: () => setTab('theme') },
      { color: '#3B82F6', title: T('سجل التدقيق'), icon: 'file-text', active: tab === 'audit',
        callback: () => setTab('audit') },
    ]}
    info={<InfoChip>{client.mode === 'demo'
      ? T('وضع تجريبي — بيانات وهمية، لا تُحفظ التغييرات')
      : T('قاعدة البيانات الحقيقية — التغييرات تُحفظ')}</InfoChip>}
    infoRight={<InfoChip>{T('إصدار القاعدة')}: {settingsView.rows[0]?.schema_version ?? '—'}</InfoChip>}>
    {tab === 'theme' && <ThemeChooser />}
    {tab === 'backup' && <Card>
      <InfoRow label={T("الوضع الحالي")}>
        {client.mode === 'demo'
          ? T('وضع تجريبي — بيانات وهمية، لا تُحفظ التغييرات')
          : T('قاعدة البيانات الحقيقية — التغييرات تُحفظ')}
      </InfoRow>
      <InfoRow label={T("وجهة النسخ الاحتياطي")}>
        {settingsView.rows[0]?.backup_destination || T('غير محددة')}
      </InfoRow>
      <InfoRow label={T("عدد النسخ المحتفظ بها")}>
        {settingsView.rows[0]?.backup_keep ?? '—'}
      </InfoRow>
      <div className="gm-actions gm-actions--mt">
        <Button variant="gold" onClick={async () => {
          try { toast(await client.backup(), 'ok'); await loadBackups(); }
          catch (e: any) { toast(errMsg(e), 'err'); }
        }}>{T("نسخ احتياطي الآن")}</Button>
        <Button icon="refresh" onClick={() => void restore.startRestore(null)}>
          {T("استرجاع من ملف")}</Button>
        <Button onClick={async () => {
          if (!window.garage?.openBackupFolder) {
            toast(T('النسخ الاحتياطي والاسترجاع يتطلبان تطبيق سطح المكتب'), 'err'); return;
          }
          try { await window.garage.openBackupFolder(); }
          catch (e: any) { toast(errMsg(e), 'err'); }
        }}>{T("فتح مجلد النسخ")}</Button>
        <Button onClick={async () => {
          try {
            const rows = await client.call('verify_all');
            setVerify(!Array.isArray(rows) || rows.length === 0
              ? T('verify_all: لا اختلافات، سلسلة الأحداث سليمة')
              : rows.map((r: any) =>
                  `${r.check_name}: ${r.detail ?? ''}`).join(' · '));
          } catch (e: any) { toast(errMsg(e), 'err'); }
        }}>{T("فحص سلامة القاعدة")}</Button>
      </div>
      {verify && <div className="gm-mt"><AlertBanner tone="info">{verify}</AlertBanner></div>}
      <div className="gm-mt">
        {!hasBridge
          ? <AlertBanner tone="info">
              {T('النسخ الاحتياطي والاسترجاع يتطلبان تطبيق سطح المكتب')}</AlertBanner>
          : <DataTable emptyText={T('لا نسخ احتياطية بعد')}
              rows={backups.map(b => ({ ...b, id: b.path }))} searchable paginable selectable
              columns={[
                { key: 'datetime', header: T('التاريخ والوقت'),
                  render: r => fmtBackupDate(r.datetime) },
                { key: 'kind', header: T('النوع'),
                  render: r => backupKindLabel(r.kind) },
                { key: 'size', header: T('الحجم'), numeric: true,
                  render: r => fmtSize(r.size) },
                { key: 'schema', header: T('إصدار القاعدة'),
                  render: r => r.schema_version ?? '—' },
                { key: 'path', header: T('المسار'),
                  render: r => <span dir="ltr" className="gm-muted">{r.path}</span> },
                { key: 'actions', header: T('إجراءات'), render: r => (
                  <span className="gm-actions">
                    <Button size="sm" icon="refresh"
                      onClick={() => void restore.startRestore(r.path)}>
                      {T('استرجاع')}</Button>
                    <Button size="sm" variant="danger" icon="trash"
                      onClick={() => setDeleteFor(r)}>{T('حذف')}</Button>
                  </span>) },
              ]} />}
      </div>
      {deleteFor && (
        <ConfirmDialog danger title={T('حذف النسخة الاحتياطية')}
          body={<>{T('سيُحذف ملف النسخة نهائياً:')}
            <div dir="ltr" className="gm-muted">{deleteFor.path}</div></>}
          confirmLabel={T('حذف')} cancelLabel={T('إلغاء')}
          onCancel={() => setDeleteFor(null)}
          onConfirm={() => gate.requireAdmin(async () => {
            try {
              await window.garage!.deleteBackup!(deleteFor.path);
              toast(T('حُذفت النسخة الاحتياطية'), 'ok');
              setDeleteFor(null); await loadBackups();
            } catch (e: any) { toast(errMsg(e), 'err'); }
          })} />)}
      {restore.modal}
      {gate.modal}
    </Card>}
    {tab === 'settings' && (form === null
      ? <Card><EmptyState text={T("جارٍ تحميل الإعدادات…")} /></Card>
      : <>
      <ThemeChooser />
      <div className="gm-mt">
      <Card>
      <FormGrid>
        <TextField label={T("اسم الورشة")} value={form.workshop_name}
          onChange={e => setForm({ ...form, workshop_name: e.target.value })} />
        <TextField label="RC" value={form.rc}
          onChange={e => setForm({ ...form, rc: e.target.value })} />
        <TextField label="NIF" value={form.nif}
          onChange={e => setForm({ ...form, nif: e.target.value })} />
        <TextField label="NIS" value={form.nis}
          onChange={e => setForm({ ...form, nis: e.target.value })} />
        <NumberField label={T("TVA الخدمات %")} value={form.tva_services}
          onChange={e => setForm({ ...form, tva_services: e.target.value })} />
        <NumberField label={T("TVA السلع %")} value={form.tva_goods}
          onChange={e => setForm({ ...form, tva_goods: e.target.value })} />
        <TextField label={T("وجهة النسخ الاحتياطي")} placeholder="D:\\GarageBackup"
          value={form.backup_destination}
          onChange={e => setForm({ ...form, backup_destination: e.target.value })} />
        <NumberField label={T("عدد النسخ المحتفظ بها")} value={form.backup_keep}
          onChange={e => setForm({ ...form, backup_keep: e.target.value })} />
      </FormGrid>
      </Card>
      </div>
      <div className="gm-mt">
      <Card title={T("شعار الورشة")}>
        <div className="gm-logo-settings" onClick={tapLogo}>
          {settingsView.rows[0]?.logo_data
            ? <img className="gm-logo-settings__preview"
                src={settingsView.rows[0].logo_data} alt={T("شعار الورشة")} />
            : <span className="gm-muted">{T("لا شعار بعد — يظهر الاسم وحده في التطبيق والفاتورة")}</span>}
          <div className="gm-actions">
            <label className="gm-btn gm-btn--sm" style={{ cursor: 'pointer' }}>
              {settingsView.rows[0]?.logo_data ? T("استبدال الشعار") : T("رفع الشعار")}
              <input type="file" accept="image/png,image/jpeg,image/svg+xml,.png,.jpg,.jpeg,.svg"
                style={{ display: 'none' }}
                onChange={async e => {
                  const file = e.target.files?.[0];
                  e.target.value = '';
                  if (!file) return;
                  if (!['image/png', 'image/jpeg', 'image/svg+xml'].includes(file.type)) {
                    toast(T("صيغة الشعار يجب أن تكون PNG أو JPG أو SVG"), 'err'); return;
                  }
                  if (file.size > 2 * 1024 * 1024) {
                    toast(T("حجم الشعار أكبر من 2MB"), 'err'); return;
                  }
                  try {
                    const dataUrl = await new Promise<string>((resolve, reject) => {
                      const reader = new FileReader();
                      reader.onload = () => resolve(String(reader.result));
                      reader.onerror = () => reject(reader.error);
                      reader.readAsDataURL(file);
                    });
                    await client.call('update_settings', [{ logo_data: dataUrl }]);
                    toast(T("حُفظ شعار الورشة"), 'ok');
                    await settingsView.reload();
                  } catch (err: any) { toast(errMsg(err), 'err'); }
                }} />
            </label>
            {settingsView.rows[0]?.logo_data && (
              <Button size="sm" variant="danger" icon="trash" onClick={async () => {
                try {
                  await client.call('update_settings', [{ logo_data: null }]);
                  toast(T("حُذف شعار الورشة"), 'ok');
                  await settingsView.reload();
                } catch (err: any) { toast(errMsg(err), 'err'); }
              }}>{T("حذف الشعار")}</Button>)}
          </div>
          <span className="gm-muted">{T("PNG أو JPG أو SVG · حتى 2MB · يظهر في القائمة الجانبية وترويسة الفاتورة")}</span>
        </div>
      </Card>
      </div>
      <div className="gm-mt">
      <Card title={T("حساب الرواتب")}>
      <FormGrid>
        <NumberField label={T("أيام العمل في الأسبوع")} value={form.work_days_per_week}
          min="1" max="7" step="1"
          onChange={e => setForm({ ...form, work_days_per_week: e.target.value })} />
        <TimeField label={T("بدء العمل")} value={form.work_start}
          onChange={e => setForm({ ...form, work_start: e.target.value })} />
        <TimeField label={T("انتهاء العمل")} value={form.work_end}
          onChange={e => setForm({ ...form, work_end: e.target.value })} />
        <NumberField label={T("معامل التأخر")} value={form.late_coeff}
          step="0.05" min="0"
          onChange={e => setForm({ ...form, late_coeff: e.target.value })} />
        <NumberField label={T("معامل الإضافية")} value={form.overtime_coeff}
          step="0.05" min="0"
          onChange={e => setForm({ ...form, overtime_coeff: e.target.value })} />
        <NumberField label={T("دقائق السماح ±")} value={form.tolerance_minutes}
          min="0" step="1"
          hint={T("عند بدء العمل وانتهائه: خارج الخصم والمكافأة")}
          onChange={e => setForm({ ...form, tolerance_minutes: e.target.value })} />
      </FormGrid>
      <InfoRow label={T("أيام العمل في الشهر")}>
        {`${(Number(form.work_days_per_week) || 0) * 4 + 3} = n×4+3`}
      </InfoRow>
      <InfoRow label={T("ساعات العمل في اليوم")}>
        {(() => {
          const [sh, sm] = form.work_start.split(':').map(Number);
          const [eh, em] = form.work_end.split(':').map(Number);
          const h = ((eh * 60 + em) - (sh * 60 + sm)) / 60;
          return Number.isFinite(h) && h > 0 ? String(Math.round(h * 100) / 100) : '—';
        })()}
      </InfoRow>
      </Card>
      </div>
      <div className="gm-mt">
      <Card title={T("كلمة سر المسؤول")}>
        {adminPwSet === null
          ? <div className="gm-muted">{T('جارٍ التحميل…')}</div>
          : <>
            <div className="gm-muted gm-mb">
              {adminPwSet
                ? T('كلمة سر المسؤول معيّنة. غيّرها بإدخال الحالية ثم الجديدة.')
                : T('لا كلمة سر مسؤول بعد. عيّن واحدة لحماية العمليات الحساسة، القراءة تبقى حرة.')}
            </div>
            <FormGrid>
              {adminPwSet &&
                <TextField label={T('كلمة السر الحالية')} type="password"
                  autoComplete="current-password" value={adminForm.current}
                  onChange={e => setAdminForm({ ...adminForm, current: e.target.value })} />}
              <TextField label={T('كلمة السر الجديدة')} type="password"
                autoComplete="new-password" value={adminForm.next}
                onChange={e => setAdminForm({ ...adminForm, next: e.target.value })} />
              <TextField label={T('تأكيد كلمة السر')} type="password"
                autoComplete="new-password" value={adminForm.confirm}
                onChange={e => setAdminForm({ ...adminForm, confirm: e.target.value })} />
            </FormGrid>
            {adminErr &&
              <div className="gm-mt"><AlertBanner tone="warn">{adminErr}</AlertBanner></div>}
            <div className="gm-actions gm-actions--mt">
              <Button variant="gold" icon="shield-check" onClick={() => void saveAdminPassword()}>
                {adminPwSet ? T('تغيير كلمة السر') : T('تعيين كلمة السر')}</Button>
            </div>
          </>}
      </Card>
      </div>
      {showDbCard && <DbConnectCard />}
      <div className="gm-actions gm-actions--mt">
        <Button variant="gold" onClick={async () => {
          try {
            // Empty field = clear it (null); the database supports that.
            await client.call('update_settings', [{
              workshop_name: form.workshop_name.trim() || null,
              rc: form.rc.trim() || null,
              nif: form.nif.trim() || null, nis: form.nis.trim() || null,
              tva_services: Number(form.tva_services) || 0,
              tva_goods: Number(form.tva_goods) || 0,
              backup_destination: form.backup_destination.trim() || null,
              backup_keep: Number(form.backup_keep) || 14,
              work_days_per_week: Number(form.work_days_per_week) || 6,
              work_start: form.work_start || '08:00',
              work_end: form.work_end || '17:00',
              late_coeff: Number(form.late_coeff) || 0,
              overtime_coeff: Number(form.overtime_coeff) || 0,
              tolerance_minutes: Number(form.tolerance_minutes) || 0,
            }]);
            toast(T('حُفظت الإعدادات في القاعدة'), 'ok');
            await settingsView.reload();
          } catch (e: any) { toast(String(e?.message ?? e), 'err'); }
        }}>{T("حفظ الإعدادات")}</Button>
      </div>
      </>)}
    {tab === 'audit' && <AuditLog />}
  </Page>;
}
