import { createContext, useCallback, useContext, useState } from 'react';
import type { ReactNode } from 'react';
import { Button } from './primitives';
import { Icon } from './icons';
import { T } from '../i18n';
import { useHorizontalSwipe, useModalPullDismiss, useSwipeDismissX } from '../hooks/useGestures';

export interface NavItem { id: string; icon: string; label: string; shortLabel?: string; key?: string; }

/** Silwane module colours: saturated square in the module bar,
    pastel chip in the sidebar, keyed by nav id. */
const NAV_COLORS: Record<string, { square: string; chip: string }> = {
  dashboard: { square: '#38BDF8', chip: '#BAE6FD' },
  appointments: { square: '#A78BFA', chip: '#DDD6FE' },
  repairs: { square: '#F59E0B', chip: '#FCD34D' },
  customers: { square: '#38BDF8', chip: '#93C5FD' },
  stock: { square: '#FBBF24', chip: '#FDE68A' },
  purchases: { square: '#EF4444', chip: '#FCA5A5' },
  workers: { square: '#22C55E', chip: '#86EFAC' },
  payments: { square: '#10B981', chip: '#A7F3D0' },
  invoices: { square: '#F97316', chip: '#FDBA74' },
  expenses: { square: '#A78BFA', chip: '#DDD6FE' },
  attachments: { square: '#60A5FA', chip: '#BFDBFE' },
  reports: { square: '#60A5FA', chip: '#93C5FD' },
  system: { square: '#F43F5E', chip: '#FDA4AF' },
  settings: { square: '#F43F5E', chip: '#FDA4AF' },
};
const navColor = (id: string) => NAV_COLORS[id] ?? { square: '#94A3B8', chip: '#E2E8F0' };

/** Theme chooser: design style + colour palette, applied via
    data-style / data-palette on <html>, persisted in localStorage. */
export type ThemeStyle = 'silwane' | 'classic' | 'dark' | 'calm';
export type ThemePalette = 'blue' | 'green' | 'violet' | 'orange';
export const THEME_STYLES: { value: ThemeStyle; label: string }[] = [
  { value: 'silwane', label: 'Silwane' },
  { value: 'classic', label: 'كلاسيكي' },
  { value: 'dark', label: 'داكن' },
  { value: 'calm', label: 'الهادئ' },
];
export const THEME_PALETTES: { value: ThemePalette; label: string; swatch: string }[] = [
  { value: 'blue', label: 'أزرق Silwane', swatch: '#1e3fb0' },
  { value: 'green', label: 'أخضر ورشة', swatch: '#047857' },
  { value: 'violet', label: 'بنفسجي', swatch: '#6d28d9' },
  { value: 'orange', label: 'برتقالي', swatch: '#c2410c' },
];
export function getTheme(): { style: ThemeStyle; palette: ThemePalette } {
  try {
    const style = localStorage.getItem('gm-theme-style');
    const palette = localStorage.getItem('gm-theme-palette');
    return {
      style: THEME_STYLES.some(t => t.value === style) ? style as ThemeStyle : 'silwane',
      palette: THEME_PALETTES.some(t => t.value === palette) ? palette as ThemePalette : 'blue',
    };
  } catch { return { style: 'silwane', palette: 'blue' }; }
}
export function applyTheme(style: ThemeStyle, palette: ThemePalette) {
  document.documentElement.dataset.style = style;
  document.documentElement.dataset.palette = palette;
  try {
    localStorage.setItem('gm-theme-style', style);
    localStorage.setItem('gm-theme-palette', palette);
  } catch { /* private mode: theme still applies for the session */ }
}
if (typeof document !== 'undefined') {
  const t = getTheme();
  document.documentElement.dataset.style = t.style;
  document.documentElement.dataset.palette = t.palette;
}

/** UI density: compact (office, original sizes) vs spacious
    (mechanic: big tiles/cards/buttons), via data-density on <html>,
    persisted in localStorage. Default is spacious (dear, 22 Dec 2026);
    a saved choice is always respected. */
export type UiDensity = 'compact' | 'spacious';
export const UI_DENSITIES: { value: UiDensity; label: string; hint: string }[] = [
  { value: 'spacious', label: 'واسع', hint: 'للميكانيكي: أزرار وبطاقات كبيرة' },
  { value: 'compact', label: 'مضغوط', hint: 'للمكتب: الأحجام الحالية' },
];
export function getDensity(): UiDensity {
  try {
    return localStorage.getItem('gm-ui-density') === 'compact' ? 'compact' : 'spacious';
  } catch { return 'spacious'; }
}
export function applyDensity(density: UiDensity) {
  document.documentElement.dataset.density = density;
  try {
    localStorage.setItem('gm-ui-density', density);
  } catch { /* private mode: density still applies for the session */ }
}
if (typeof document !== 'undefined') {
  document.documentElement.dataset.density = getDensity();
}

/** Interface style: 'current' is the built interface exactly as-is
    (sidebar + compact/spacious density above, untouched); 'mechanic'
    is the spacious mockup design dear approved 22 Dec 2026, added as
    ANOTHER interface beside it. Via data-interface on <html>,
    persisted in localStorage. Default stays 'current'. */
export type UiInterface = 'current' | 'mechanic';
export const UI_INTERFACES: { value: UiInterface; label: string; hint: string }[] = [
  { value: 'current', label: 'الحالية', hint: 'الشريط الجانبي والكثافة كما هي' },
  { value: 'mechanic', label: 'الميكانيكي', hint: 'بلاطات وبطاقات كبيرة كما في الصورة النمطية' },
];
export function getInterface(): UiInterface {
  try {
    return localStorage.getItem('gm-ui-interface') === 'mechanic' ? 'mechanic' : 'current';
  } catch { return 'current'; }
}
export function applyInterface(ui: UiInterface) {
  document.documentElement.dataset.interface = ui;
  try {
    localStorage.setItem('gm-ui-interface', ui);
  } catch { /* private mode: interface still applies for the session */ }
}
if (typeof document !== 'undefined') {
  document.documentElement.dataset.interface = getInterface();
}

/** Touch gestures (modal pull-close, toast swipe, tab swipe): behaviour
    in every theme/interface, device-local toggle in Settings. */
export function getGestures(): boolean {
  try { return localStorage.getItem('gm-gestures') !== 'off'; }
  catch { return true; }
}
export function applyGestures(on: boolean) {
  document.documentElement.dataset.gestures = on ? 'on' : 'off';
  try { localStorage.setItem('gm-gestures', on ? 'on' : 'off'); }
  catch { /* private mode */ }
}
if (typeof document !== 'undefined') {
  document.documentElement.dataset.gestures = getGestures() ? 'on' : 'off';
}

/** Silwane icon toolbar: rounded coloured icon buttons with labels.
    Screens compose their actions with ToolButton inside Toolbar. */
export function Toolbar({ children }: { children: ReactNode }) {
  return <div className="gm-toolbar" role="toolbar">{children}</div>;
}

/** Darken a hex colour until white glyphs on it reach WCAG AA
    contrast (>= 4.5:1), preserving hue. Tool icon squares arrive
    as bright Silwane colours (amber/sky/green) where white icons
    were ~2.2:1. */
function contrastSafe(color: string): string {
  const m = /^#([0-9a-f]{6})$/i.exec(color.trim());
  if (!m) return color;
  let [r, g, b] = [0, 2, 4].map(i => parseInt(m[1].slice(i, i + 2), 16));
  const lum = (v: number) => {
    const c = v / 255;
    return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
  };
  const ratio = () => 1.05 / (0.2126 * lum(r) + 0.7152 * lum(g) + 0.0722 * lum(b) + 0.05);
  while (ratio() < 4.5 && (r > 0 || g > 0 || b > 0)) {
    r = Math.floor(r * 0.92); g = Math.floor(g * 0.92); b = Math.floor(b * 0.92);
  }
  return `#${[r, g, b].map(v => v.toString(16).padStart(2, '0')).join('')}`;
}

export function ToolButton({ icon, label, color = '#3B82F6', hot, active, disabled, badge, onClick, title }: {
  icon: string; label: string; color?: string; hot?: boolean; active?: boolean;
  disabled?: boolean; badge?: number | string; onClick?: () => void; title?: string;
}) {
  return (
    <button type="button" className={`gm-tool${hot ? ' is-hot' : ''}${active ? ' is-active' : ''}`}
      disabled={disabled} onClick={onClick} title={title ?? label}
      aria-pressed={active === undefined ? undefined : active}>
      <span className="gm-tool__icon" style={{ background: contrastSafe(color) }} aria-hidden>
        <Icon name={icon} size={16} />
        {badge !== undefined && badge !== '' &&
          <span className="gm-tool__badge">{badge}</span>}
      </span>
      <span className="gm-tool__label">{label}</span>
    </button>
  );
}


/** Frameless window controls (Tauri decorations:false): our chrome bar
    is the window bar. Browser demo: no Tauri bridge, buttons no-op. */
function tauriWindow(): any | null {
  const w = window as any;
  try { return w.__TAURI__?.window?.getCurrentWindow?.() ?? null; } catch { return null; }
}
const winAction = (fn: (win: any) => Promise<unknown>) => () => {
  const win = tauriWindow();
  if (win) fn(win).catch(() => { /* browser demo / no permission */ });
};
const winMinimize = winAction(w => w.minimize());
const winToggleMaximize = winAction(w => w.toggleMaximize());
const winClose = winAction(w => w.close()); // emits CloseRequested -> auto-backup in Rust

/** App shell, Silwane style: chrome bar, blue module bar, white pastel
    sidebar, dark slate bar + pale-yellow tab above the content. */
export function AppShell({ nav, active, onNavigate, search, onSearch, searchPlaceholder,
  backupLabel, headerActions, brandName, logo, children }: {
  nav: NavItem[]; active: string; onNavigate: (id: string) => void;
  search: string; onSearch: (v: string) => void; searchPlaceholder: string;
  backupLabel?: string; headerActions?: ReactNode;
  brandName?: string; logo?: string | null; children: ReactNode;
}) {
  const activeItem = nav.find(item => item.id === active);
  /* Solution B: current interface keeps the labelled module bar as the
     navigation; the sidebar is an icon rail (tooltips = full names),
     expandable for search + names. Mechanic hides the sidebar anyway. */
  const [sideOpen, setSideOpen] = useState(false);
  const sideSwipe = useHorizontalSwipe(
    () => setSideOpen(false), () => setSideOpen(false), 48);
  return (
    <div className="gm-shell">
      <div className="gm-chrome" data-tauri-drag-region onDoubleClick={winToggleMaximize}>
        <div className="gm-chrome__title" data-tauri-drag-region>
          <Icon name="lock" size={15} />
          <span className="gm-chrome__mark" aria-hidden>W</span>
          <span className="gm-chrome__title-current">KoniX Warshati{activeItem ? <> — {activeItem.label}</> : null}</span>
          <span className="gm-chrome__title-mechanic">KoniX Warshati — {T('كونيكس ورشتي')}</span>
        </div>
        <span className="gm-chrome__date">
          <Icon name="calendar" size={22} />
          {new Date().toLocaleDateString(
            document.documentElement.lang === 'fr' ? 'fr-FR' : 'ar-DZ',
            { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' })}
        </span>
        {backupLabel &&
          <span className="gm-chip"><span className="gm-chip__dot" aria-hidden />{backupLabel}</span>}
        {headerActions && <div className="gm-header__actions">{headerActions}</div>}
        <div className="gm-chrome__modules" aria-hidden>
          <Icon name="grid" size={15} />{T('كل الوحدات')}
        </div>
        <div className="gm-wincontrols">
          <button type="button" aria-label={T('تصغير')} title={T('تصغير')} onClick={winMinimize}>—</button>
          <button type="button" aria-label={T('تكبير')} title={T('تكبير')} onClick={winToggleMaximize}>▢</button>
          <button type="button" className="is-close" aria-label={T('إغلاق')} title={T('إغلاق')} onClick={winClose}>✕</button>
        </div>
      </div>
      <nav className="gm-modbar" aria-label={T('كل الوحدات')}>
        <span className="gm-modbar__wins" aria-hidden><i /><i className="is-wide" /></span>
        {nav.map(item => (
          <button key={item.id} type="button"
            className={`gm-modbar__item${active === item.id ? ' is-on' : ''}`}
            title={item.key ? `${item.label} (Alt+${item.key})` : item.label}
            aria-current={active === item.id ? 'page' : undefined}
            onClick={() => onNavigate(item.id)}>
            <i style={{ background: navColor(item.id).square }} aria-hidden />
            <span className="gm-modbar__icon" aria-hidden
              style={{ background: contrastSafe(navColor(item.id).square) }}>
              <Icon name={item.icon} size={24} />
            </span>
            <span className="gm-modbar__label">{item.shortLabel ?? item.label}</span>
          </button>
        ))}
      </nav>
      <div className="gm-body">
        {sideOpen && (
          <div className="gm-sidebar-scrim" aria-hidden="true"
            onClick={() => setSideOpen(false)} />
        )}
        <aside className={`gm-sidebar${sideOpen ? ' is-expanded' : ''}`}
          {...(sideOpen ? sideSwipe : {})}>
          <button type="button" className="gm-side-toggle"
            aria-expanded={sideOpen}
            aria-label={sideOpen ? T('طي الشريط الجانبي') : T('توسيع الشريط الجانبي')}
            title={sideOpen ? T('طي الشريط الجانبي') : T('توسيع الشريط الجانبي')}
            onClick={() => setSideOpen(o => !o)}>
            <Icon name={sideOpen ? 'x' : 'grid'} size={18} />
          </button>
          <label className="gm-side-search">
            <input type="search" value={search} onChange={e => onSearch(e.target.value)}
              onFocus={() => setSideOpen(true)}
              placeholder={searchPlaceholder} aria-label={searchPlaceholder} />
            <kbd className="gm-side-search__kbd" dir="ltr" aria-hidden="true">Ctrl+K</kbd>
          </label>
          <nav className="gm-nav" aria-label={T('كل الوحدات')}>
            {nav.map(item => (
              <button key={item.id} type="button"
                className={`gm-nav__item${active === item.id ? ' is-active' : ''}`}
                aria-current={active === item.id ? 'page' : undefined}
                aria-label={item.label}
                title={item.key ? `${item.label} (Alt+${item.key})` : item.label}
                onClick={() => onNavigate(item.id)}>
                <span className="gm-nav__chip" aria-hidden
                  style={{ background: contrastSafe(navColor(item.id).square) }}>
                  <Icon name={item.icon} size={19} />
                </span>
                <span className="gm-nav__label">{item.label}</span>
                <span className="gm-nav__arrow" aria-hidden>‹</span>
              </button>
            ))}
          </nav>
          <div className="gm-brand">
            {logo
              ? <img className="gm-brand__logo" src={logo} alt="" />
              : <span className="gm-brand__mark" aria-hidden>W</span>}
            <div className="gm-brand__text">
              <small>KONIX WARSHATI</small>
              <div className="gm-brand__name">{brandName || T('كونيكس ورشتي')}</div>
            </div>
          </div>
          <div className="gm-sidebar__foot">
            <i aria-hidden /><span>{T('بيانات محلية · تعمل دون اتصال')}</span>
          </div>
        </aside>
        <div className="gm-main">
          <main className="gm-content">{children}</main>
        </div>
      </div>
    </div>
  );
}

export function PageHeader({ title, subtitle, actions, keep }: {
  title: string; subtitle?: string; actions?: ReactNode; keep?: boolean;
}) {
  /* Screen name already shows in module bar + sidebar + chrome title:
     the big repeated title/subtitle are dropped, actions stay.
     keep=true only where the heading carries real information. */
  if (!keep && !actions) return null;
  return (
    <div className="gm-pagehead">
      {keep && <div className="gm-pagehead__text">
        <h1 className="gm-pagehead__title">{title}</h1>
        {subtitle && <div className="gm-pagehead__sub">{subtitle}</div>}
      </div>}
      {actions && <div className="gm-pagehead__actions">{actions}</div>}
    </div>
  );
}

export function SectionTitle({ children }: { children: ReactNode }) {
  return <h2 className="gm-section-title">{children}</h2>;
}

export function Tabs<T extends string>({ tabs, value, onChange }: {
  tabs: { value: T; label: string }[]; value: T; onChange: (v: T) => void;
}) {
  const step = (delta: number) => {
    if (tabs.length < 2) return;
    const cur = tabs.findIndex(t => t.value === value);
    if (cur < 0) return;
    const next = tabs[(cur + delta + tabs.length) % tabs.length];
    if (next) onChange(next.value);
  };
  const swipe = useHorizontalSwipe(() => step(1), () => step(-1), 44);
  return (
    <div role="tablist" className="gm-tabs" {...swipe}>
      {tabs.map(t => (
        <button key={t.value} type="button" role="tab" aria-selected={value === t.value}
          className={`gm-tab${value === t.value ? ' is-active' : ''}`}
          onClick={() => onChange(t.value)}>
          {t.label}
        </button>
      ))}
    </div>
  );
}

export function Modal({ title, subtitle, onClose, actions, wide, xl, children }: {
  title: string; subtitle?: string; onClose: () => void; wide?: boolean; xl?: boolean;
  actions?: ReactNode; children: ReactNode;
}) {
  const { handleProps, boxStyle } = useModalPullDismiss(onClose);
  return (
    <div className="gm-modal" role="dialog" aria-modal="true" aria-label={title}>
      <button className="gm-modal__backdrop" aria-label={T('إغلاق')} onClick={onClose} tabIndex={-1} />
      <div className={`gm-modal__box${xl ? ' is-xl' : wide ? ' is-wide' : ''}`} style={boxStyle}>
        <div className="gm-modal__grab" aria-hidden="true" {...handleProps} />
        <div className="gm-modal__head" {...handleProps}>
          <div>
            <h2 className="gm-modal__title">{title}</h2>
            {subtitle && <p className="gm-modal__subtitle">{subtitle}</p>}
          </div>
          <button type="button" className="gm-modal__close" aria-label={T('إغلاق')} onClick={onClose}>
            <Icon name="x" size={18} />
          </button>
        </div>
        <div className="gm-modal__body">{children}</div>
        {actions && <div className="gm-modal__actions">{actions}</div>}
      </div>
    </div>
  );
}

/** Confirmation for destructive/irreversible actions (approve invoice, close month…). */
export function ConfirmDialog({ title, body, confirmLabel, cancelLabel, danger, onConfirm, onCancel }: {
  title: string; body: ReactNode; confirmLabel: string; cancelLabel: string;
  danger?: boolean; onConfirm: () => void; onCancel: () => void;
}) {
  return (
    <Modal title={title} onClose={onCancel} actions={<>
      <Button onClick={onCancel}>{cancelLabel}</Button>
      <Button variant={danger ? 'danger' : 'gold'} onClick={onConfirm}>{confirmLabel}</Button>
    </>}>{body}</Modal>
  );
}

/** Warning-then-confirm pattern returned by DB procedures
    (GM_STOCK_NEGATIVE, GM_APPOINTMENT_OVERLAP): show detail, confirm re-calls with flag. */
export function WarningConfirmDialog({ title, detail, confirmLabel, cancelLabel, onConfirm, onCancel }: {
  title: string; detail: string; confirmLabel: string; cancelLabel: string;
  onConfirm: () => void; onCancel: () => void;
}) {
  return (
    <ConfirmDialog title={title} confirmLabel={confirmLabel} cancelLabel={cancelLabel}
      onConfirm={onConfirm} onCancel={onCancel}
      body={<div role="alert" className="gm-alert gm-alert--warn"><span>{detail}</span></div>} />
  );
}

/* Toasts */
interface Toast { id: number; text: string; tone: 'ok' | 'err' | 'info'; }
const ToastCtx = createContext<(text: string, tone?: Toast['tone']) => void>(() => {});
export const useToast = () => useContext(ToastCtx);

function ToastItem({ toast, onDismiss }: { toast: Toast; onDismiss: (id: number) => void }) {
  const { gestureProps, style } = useSwipeDismissX(() => onDismiss(toast.id));
  return (
    <div role="status" className={`gm-toast gm-toast--${toast.tone}`}
      style={style} {...gestureProps}
      onClick={() => onDismiss(toast.id)}>
      {toast.text}
    </div>
  );
}

export function ToastProvider({ children }: { children: ReactNode }) {
  const [toasts, setToasts] = useState<Toast[]>([]);
  const dismiss = useCallback((id: number) => {
    setToasts(t => t.filter(x => x.id !== id));
  }, []);
  const push = useCallback((text: string, tone: Toast['tone'] = 'info') => {
    const id = Date.now() + Math.random();
    setToasts(t => [...t, { id, text, tone }]);
    setTimeout(() => setToasts(t => t.filter(x => x.id !== id)), 4200);
  }, []);
  return (
    <ToastCtx.Provider value={push}>
      {children}
      <div className="gm-toasts">
        {toasts.map(t => (
          <ToastItem key={t.id} toast={t} onDismiss={dismiss} />
        ))}
      </div>
    </ToastCtx.Provider>
  );
}
