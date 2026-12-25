import { useEffect, useRef, useState } from 'react';
import { AlertBanner, AppShell, Button, Card, Modal } from './components';
import { Icon } from './components/icons';
import { client } from './data/client';
import { T, useI18n } from './i18n';
import {
  Appointments, Attachments, Customers, Dashboard, Expenses, Invoices, JobCardPopup, Payments,
  FirstRunSetup, PurchasesSales, Repairs, Reports, Stock, System, Workers, type JobRef,
} from './screens/screens';

const NAV = [
  { id: 'dashboard', icon: 'dashboard', label: 'لوحة التحكم', key: '1' },
  { id: 'appointments', icon: 'calendar', label: 'المواعيد', key: '2' },
  { id: 'repairs', icon: 'wrench', label: 'الإصلاحات', key: '3' },
  { id: 'customers', icon: 'car', label: 'الزبائن والسيارات', shortLabel: 'الزبائن', key: '4' },
  { id: 'stock', icon: 'package', label: 'القطع والمخزون', shortLabel: 'القطع', key: '5' },
  { id: 'purchases', icon: 'cart', label: 'المشتريات والمبيعات', shortLabel: 'المشتريات', key: '6' },
  { id: 'workers', icon: 'users', label: 'العمال', key: '7' },
  { id: 'payments', icon: 'banknote', label: 'المدفوعات والديون', shortLabel: 'المدفوعات', key: '8' },
  { id: 'invoices', icon: 'file-text', label: 'الفواتير', key: '9' },
  { id: 'expenses', icon: 'trending-down', label: 'المصاريف', key: '0' },
  { id: 'attachments', icon: 'image', label: 'المرفقات والصور', shortLabel: 'المرفقات', key: '-' },
  { id: 'reports', icon: 'bar-chart', label: 'التقارير', key: '=' },
  { id: 'system', icon: 'sliders', label: 'النظام', key: '\\' },
];

export function App() {
  const { lang, toggleLang } = useI18n();
  const nav = NAV.map(item => ({ ...item, label: T(item.label),
    shortLabel: 'shortLabel' in item ? T(item.shortLabel as string) : undefined }));
  const [screen, setScreen] = useState('dashboard');
  const [jobRef, setJobRef] = useState<{
    jobId: string | null; workOrderId: string | null; appointmentId: string | null;
  } | null>(null);
  // No job-cards menu/page: the card is only a popup over the current screen.
  // It opens by job id, or by work order/appointment when job_id is missing.
  const openJob = (ref: JobRef) => setJobRef(typeof ref === 'string'
    ? { jobId: ref, workOrderId: null, appointmentId: null }
    : { jobId: ref.jobId ?? null, workOrderId: ref.workOrderId ?? null,
        appointmentId: ref.appointmentId ?? null });
  const navigate = (id: string) => { setJobRef(null); setScreen(id); };
  const [search, setSearch] = useState('');
  const [helpOpen, setHelpOpen] = useState(false);
  /* Keyboard shortcuts (dear, 22 Dec 2026): Alt+1..9/0/-/= /\ modules,
     Alt+arrows page tabs, Alt+N new, Ctrl+K search, Ctrl+S save,
     Ctrl+P print, Esc close popup, ? / F1 help. Enter in an edit form
     moves to the next input; on the last field it saves. Works in both
     interfaces (current + mechanic) since it lives in the shell. */
  useEffect(() => {
    const typing = (el: EventTarget | null) =>
      el instanceof HTMLTextAreaElement
      || (el instanceof HTMLInputElement
        && !['checkbox', 'radio', 'button', 'submit'].includes(el.type));
    const onKey = (e: KeyboardEvent) => {
      const el = e.target as HTMLElement | null;
      if (e.key === 'Enter' && !e.ctrlKey && !e.altKey && !e.metaKey
          && (el instanceof HTMLInputElement || el instanceof HTMLSelectElement)
          && !['search', 'checkbox', 'radio', 'file', 'button', 'submit']
            .includes((el as HTMLInputElement).type)) {
        const box = el.closest('.gm-modal__box') ?? el.closest('form')
          ?? el.closest('.gm-page__content');
        if (!box) return;
        const fields = [...box.querySelectorAll<HTMLElement>(
          'input:not([type=hidden]):not([type=checkbox]):not([type=radio])'
          + ':not([type=file]):not([disabled]), select:not([disabled])')]
          .filter(f => f.offsetParent !== null);
        const idx = fields.indexOf(el);
        if (idx < 0) return;
        e.preventDefault();
        if (idx < fields.length - 1) {
          fields[idx + 1].focus();
          (fields[idx + 1] as HTMLInputElement).select?.();
        } else {
          const save = box.querySelector<HTMLButtonElement>(
            '.gm-modal__actions .gm-btn--gold, .gm-actions .gm-btn--gold');
          save?.click();
        }
        return;
      }
      if (e.key === 'Escape') {
        const closes = document.querySelectorAll<HTMLButtonElement>(
          '.gm-modal__close');
        if (closes.length) { e.preventDefault(); closes[closes.length - 1].click(); }
        return;
      }
      if ((e.ctrlKey || e.metaKey) && !e.altKey) {
        const k = e.key.toLowerCase();
        if (k === 'k') {
          e.preventDefault();
          document.querySelector<HTMLInputElement>('.gm-side-search input')?.focus();
        } else if (k === 's') {
          const save = document.querySelector<HTMLButtonElement>(
            '.gm-modal__actions .gm-btn--gold, .gm-actions .gm-btn--gold');
          if (save) { e.preventDefault(); save.click(); }
        } else if (k === 'p') {
          const printBtn = document.querySelector<HTMLButtonElement>(
            '.gm-print-fab--primary')
            ?? [...document.querySelectorAll<HTMLButtonElement>('.gm-toolbar .gm-tool')]
              .find(b => /طباعة|imprim/i.test(b.textContent ?? ''));
          if (printBtn && !printBtn.disabled) {
            e.preventDefault(); printBtn.click();
          }
        }
        return;
      }
      if (e.altKey && !e.ctrlKey && !e.metaKey) {
        const item = NAV.find(n => n.key === e.key);
        if (item) { e.preventDefault(); navigate(item.id); return; }
        if (e.key === 'ArrowLeft' || e.key === 'ArrowRight') {
          const tabs = [...document.querySelectorAll<HTMLButtonElement>(
            '.gm-toolbar .gm-tool[aria-pressed]')].filter(b => !b.disabled);
          if (tabs.length < 2) return;
          e.preventDefault();
          const cur = tabs.findIndex(b => b.getAttribute('aria-pressed') === 'true');
          const rtl = document.documentElement.dir !== 'ltr';
          const forward = rtl ? e.key === 'ArrowLeft' : e.key === 'ArrowRight';
          const next = tabs[(cur + (forward ? 1 : -1) + tabs.length) % tabs.length];
          next?.click();
          return;
        }
        if (e.key.toLowerCase() === 'n' && !typing(el)) {
          const btn = [...document.querySelectorAll<HTMLButtonElement>(
            '.gm-toolbar .gm-tool')]
            .find(b => !b.disabled
              && /جديد|جديدة|بداية|nouveau|nouvelle|\+/i.test(b.textContent ?? ''));
          if (btn) { e.preventDefault(); btn.click(); }
          return;
        }
      }
      if ((e.key === '?' || e.key === 'F1') && !typing(el)) {
        e.preventDefault(); setHelpOpen(h => !h);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  });
  const [results, setResults] = useState<any[]>([]);
  const searchSeq = useRef(0);
  useEffect(() => {
    const q = search.trim();
    const seq = ++searchSeq.current;
    if (q.length < 2) { setResults([]); return; }
    const t = setTimeout(() => {
      client.call('search', [q])
        .then(r => { if (searchSeq.current === seq) setResults(Array.isArray(r) ? r : []); })
        .catch(() => { if (searchSeq.current === seq) setResults([]); });
    }, 250);
    return () => clearTimeout(t);
  }, [search]);
  const [backupDest, setBackupDest] = useState('');
  const [brand, setBrand] = useState<{ name?: string; logo?: string | null }>({});
  // First run: setup_done false shows the setup form instead of the app.
  // Undefined (demo / old DB without migration 021) counts as done.
  const [setup, setSetup] = useState<{ done: boolean; settings: any }>(
    { done: true, settings: null });
  const [setupTick, setSetupTick] = useState(0);
  useEffect(() => {
    client.view('settings')
      .then(rows => {
        setBackupDest(rows[0]?.backup_destination ?? '');
        setBrand({ name: rows[0]?.workshop_name || undefined,
          logo: rows[0]?.logo_data ?? null });
        setSetup({ done: rows[0]?.setup_done !== false, settings: rows[0] ?? {} });
      })
      .catch(() => setBackupDest(''));
  }, [screen, setupTick]);
  const [dbOffline, setDbOffline] = useState<string | null>(null);
  useEffect(() => {
    const onOffline = (e: Event) =>
      setDbOffline((e as CustomEvent).detail ?? 'database not connected');
    window.addEventListener('garage-db-offline', onOffline);
    window.garage?.status?.().then(s => { if (!s.connected) setDbOffline(s.error); })
      .catch(() => {});
    return () => window.removeEventListener('garage-db-offline', onOffline);
  }, []);
  if (!setup.done) {
    return <FirstRunSetup settings={setup.settings ?? {}}
      onDone={() => setSetupTick(t => t + 1)} />;
  }
  return (
    <AppShell nav={nav} active={screen} onNavigate={navigate}
      search={search} onSearch={setSearch}
      searchPlaceholder={T('ابحث برقم التسجيل أو الهاتف أو الاسم…')}
      backupLabel={backupDest ? T('وجهة النسخ: {0}', backupDest) : undefined}
      brandName={brand.name} logo={brand.logo}
      headerActions={<>
        <Button size="sm" variant="ghost" onClick={() => setHelpOpen(true)}
          title={T('اختصارات لوحة المفاتيح')} aria-label={T('اختصارات لوحة المفاتيح')}>
          <Icon name="keyboard" size={16} />
        </Button>
        <Button size="sm" variant="ghost" onClick={toggleLang}
          title={T('تغيير اللغة والاتجاه')} aria-label={T('تغيير اللغة والاتجاه')}>
          <Icon name="globe" size={16} /> {lang === 'ar' ? 'Français' : 'العربية'}
        </Button>
      </>}>
      {dbOffline && (
        <div className="gm-mb">
          <AlertBanner tone="warn">
            {T('قاعدة البيانات غير متصلة — الواجهة تعمل ببيانات تجريبية ولن تُحفظ التغييرات.')}
            <span dir="ltr" className="gm-muted">{dbOffline}</span>
            <Button size="sm" onClick={() => window.location.reload()}>{T('إعادة المحاولة')}</Button>
          </AlertBanner>
        </div>
      )}
      {search.trim().length >= 2 && (
        <div className="gm-mb">
          <Card title={T('نتائج البحث')}>
            {results.length === 0
              ? <span className="gm-muted">{T('لا نتائج لـ «')}{search.trim()}{T('»')}</span>
              : results.map((r, i) => (
                <div key={i} className="gm-row">
                  <span><b>{r.title}</b> <span className="gm-muted">{r.detail}</span></span>
                  <Button size="sm" onClick={() => { navigate(r.screen); setSearch(''); }}>
                    {T('فتح')}</Button>
                </div>))}
          </Card>
        </div>
      )}
      {screen === 'dashboard' && <Dashboard go={navigate} openJob={openJob} />}
      {screen === 'appointments' && <Appointments openJob={openJob} />}
      {screen === 'repairs' && <Repairs openJob={openJob} />}
      {screen === 'customers' && <Customers />}
      {screen === 'stock' && <Stock />}
      {screen === 'purchases' && <PurchasesSales />}
      {screen === 'workers' && <Workers />}
      {screen === 'payments' && <Payments />}
      {screen === 'invoices' && <Invoices />}
      {screen === 'expenses' && <Expenses />}
      {screen === 'attachments' && <Attachments />}
      {screen === 'reports' && <Reports />}
      {screen === 'system' && <System />}
      {jobRef && <JobCardPopup jobId={jobRef.jobId} workOrderId={jobRef.workOrderId}
        appointmentId={jobRef.appointmentId} onClose={() => setJobRef(null)} />}
      {helpOpen && <Modal title={T('اختصارات لوحة المفاتيح')}
        onClose={() => setHelpOpen(false)}
        actions={<Button onClick={() => setHelpOpen(false)}>{T('إغلاق')}</Button>}>
        <table className="gm-table"><tbody>
          {nav.map(item => (
            <tr key={item.id}><td>{item.label}</td>
              <td dir="ltr"><kbd>Alt+{item.key}</kbd></td></tr>))}
          {[
            ['التبويب التالي / السابق في الصفحة', 'Alt+← / Alt+→'],
            ['جديد (إصلاح، شراء، قطعة…)', 'Alt+N'],
            ['البحث', 'Ctrl+K'],
            ['حفظ', 'Ctrl+S'],
            ['طباعة', 'Ctrl+P'],
            ['إغلاق النافذة المنبثقة', 'Esc'],
            ['الحقل التالي في نموذج التعديل', 'Enter'],
            ['هذه المساعدة', '?'],
          ].map(([label, keys]) => (
            <tr key={keys}><td>{T(label)}</td>
              <td dir="ltr"><kbd>{keys}</kbd></td></tr>))}
        </tbody></table>
      </Modal>}
    </AppShell>
  );
}
