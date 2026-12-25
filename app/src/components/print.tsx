import { useEffect, useRef, useState, type ReactNode } from 'react';
import { Modal, useToast } from './layout';
import { client } from '../data/client';
import { Button, Money } from './primitives';
import { Icon } from './icons';
import { T, isFr } from '../i18n';
import { ResolvedPhoto } from './photo';

/** A4 sheet: exactly 210×297mm on screen, @page A4 when printed.
    One template for the job card (بطاقة المهمة) and the invoice. */
export function A4Sheet({ workshop, logo, title, number, date, meta, children }: {
  workshop: string; logo?: string | null; title: string; number?: string; date?: string;
  meta?: ReactNode; children: ReactNode;
}) {
  return (
    <div className="gm-a4">
      <div className="gm-a4__head">
        <div className="gm-print-brand">
          {logo && <img className="gm-print-logo" src={logo} alt="" />}
          <div>
          <h1>{workshop}</h1>
          <div className="gm-a4__meta">{title}{number ? ` — ${number}` : ''}</div>
          </div>
        </div>
        <div className="gm-a4__meta">{date}</div>
      </div>
      {meta && <div className="gm-a4__meta">{meta}</div>}
      {children}
    </div>
  );
}

export interface PrintLine { description: string; qty?: number; amount: number; }

export function PrintLines({ title, lines }: { title: string; lines: PrintLine[] }) {
  if (lines.length === 0) return null;
  return <>
    <h2>{title}</h2>
    <table>
      <thead><tr><th>{T('الوصف')}</th><th className="num">{T('الكمية')}</th><th className="num">{T('المبلغ')}</th></tr></thead>
      <tbody>
        {lines.map((l, i) => (
          <tr key={i}><td>{l.description}</td>
            <td className="num">{l.qty ?? 1}</td>
            <td className="num"><Money value={l.amount} /></td></tr>
        ))}
      </tbody>
    </table>
  </>;
}

export function PrintPhotos({ photos }: {
  photos: { id: string; file_path?: any; description?: string | null }[];
}) {
  if (photos.length === 0) return null;
  return <>
    <h2>{T('الصور')}</h2>
    <div className="gm-a4__photos">
      {photos.map(p => (
        <ResolvedPhoto key={p.id} path={p.file_path} alt={p.description ?? ''} />))}
    </div>
  </>;
}

/** Print preview modal: shows the A4 sheet. The طباعة button (and the
    printer FAB) opens a small menu aligned to it: طباعة = real print
    dialog (window.print, print CSS sends only the sheet), حفظ PDF =
    client.savePdf(title) (Tauri save_pdf; demo/Electron fallback prints).
    Menu closes on outside click or Esc. Same for every preview
    (purchase invoice, sale invoice, job card/invoice). */
export function PrintPreview({ title, printTitle, onClose, children }: {
  title: string;
  /** File/print title for savePdf; defaults to the modal title. */
  printTitle?: string;
  onClose: () => void; children: ReactNode;
}) {
  const toast = useToast();
  const boxRef = useRef<HTMLDivElement>(null);
  const sheetRef = useRef<HTMLDivElement>(null);
  const [fit, setFit] = useState(0.6);
  const [scale, setScale] = useState<number | null>(null); // null = fit
  const [sheet, setSheet] = useState({ w: 794, h: 1123 });
  const [menu, setMenu] = useState<null | 'bar' | 'fab'>(null);
  const zoom = scale ?? fit;
  useEffect(() => {
    const box = boxRef.current, root = sheetRef.current;
    if (!box || !root) return;
    const measure = () => {
      const el = root.firstElementChild as HTMLElement | null;
      const w = el?.offsetWidth || 794, h = el?.offsetHeight || 1123;
      setSheet({ w, h });
      const availW = box.clientWidth - 28;
      const availH = Math.min(window.innerHeight * 0.72, 900);
      setFit(Math.max(0.1, Math.min(availW / w, availH / h, 1)));
    };
    measure();
    const ro = new ResizeObserver(measure);
    ro.observe(box); ro.observe(root);
    return () => ro.disconnect();
  }, []);
  useEffect(() => {
    if (!menu) return;
    const onDown = (e: MouseEvent) => {
      if (!(e.target as HTMLElement).closest('.gm-print-menuwrap')) setMenu(null);
    };
    const onKey = (e: KeyboardEvent) => { if (e.key === 'Escape') setMenu(null); };
    document.addEventListener('mousedown', onDown);
    document.addEventListener('keydown', onKey);
    return () => {
      document.removeEventListener('mousedown', onDown);
      document.removeEventListener('keydown', onKey);
    };
  }, [menu]);
  const clamp = (v: number) => Math.min(2.5, Math.max(fit * 0.5, v));
  const doPrint = () => { setMenu(null); window.print(); };
  const doSavePdf = async () => {
    setMenu(null);
    try {
      const path = await client.savePdf(printTitle ?? title);
      if (path) toast(T('حُفظ PDF: {0}', path), 'ok');
    } catch (e: any) { toast(String(e?.message ?? e), 'err'); }
  };
  const menuItems = (
    <span className="gm-print-menu" role="menu">
      <button type="button" role="menuitem" onClick={doPrint}>
        <Icon name="printer" size={16} />{T('طباعة')}</button>
      <button type="button" role="menuitem" onClick={() => void doSavePdf()}>
        <Icon name="download" size={16} />{T('حفظ PDF')}</button>
    </span>
  );
  const fab = (icon: string, label: string, fn: () => void, primary = false) => (
    <button type="button" className={`gm-print-fab${primary ? ' gm-print-fab--primary' : ''}`}
      title={label} aria-label={label} onClick={fn}><Icon name={icon} size={19} /></button>
  );
  return (
    <Modal title={title} subtitle={T('معاينة A4 — 210×297 مم')} onClose={onClose} wide
      actions={<>
        <Button onClick={onClose}>{T('إغلاق')}</Button>
        <span className="gm-print-menuwrap">
          <Button variant="gold" icon="printer" aria-haspopup="menu"
            aria-expanded={menu === 'bar'}
            onClick={() => setMenu(m => m === 'bar' ? null : 'bar')}>{T('طباعة')}</Button>
          {menu === 'bar' && menuItems}
        </span>
      </>}>
      <div className="gm-print-wrap">
        <div className="gm-print-preview" ref={boxRef}
          style={{ height: Math.round(sheet.h * fit) + 28 }}>
          <div className="gm-print-spacer"
            style={{ width: Math.round(sheet.w * zoom), height: Math.round(sheet.h * zoom) }}>
            <div className="gm-print-root" ref={sheetRef}
              style={{ transform: `scale(${zoom})` }}>{children}</div>
          </div>
        </div>
        <div className="gm-print-fabs">
          <span className="gm-print-zoom">{Math.round(zoom * 100)}%</span>
          {fab('minus', T('تصغير'), () => setScale(clamp(zoom / 1.25)))}
          {fab('plus', T('تكبير'), () => setScale(clamp(zoom * 1.25)))}
          {fab('maximize', T('ملاءمة الشاشة'), () => setScale(null))}
          <span className="gm-print-menuwrap gm-print-menuwrap--fab">
            {fab('printer', T('طباعة'),
              () => setMenu(m => m === 'fab' ? null : 'fab'), true)}
            {menu === 'fab' && menuItems}
          </span>
        </div>
      </div>
    </Modal>
  );
}

/* Amount in words (integer dinars), Arabic + French, up to millions. */
const AR_ONES = ['', 'واحد', 'اثنان', 'ثلاثة', 'أربعة', 'خمسة', 'ستة', 'سبعة',
  'ثمانية', 'تسعة', 'عشرة', 'أحد عشر', 'اثنا عشر', 'ثلاثة عشر', 'أربعة عشر',
  'خمسة عشر', 'ستة عشر', 'سبعة عشر', 'ثمانية عشر', 'تسعة عشر'];
const AR_TENS = ['', '', 'عشرون', 'ثلاثون', 'أربعون', 'خمسون', 'ستون', 'سبعون',
  'ثمانون', 'تسعون'];
const AR_HUNDREDS = ['', 'مائة', 'مائتان', 'ثلاثمائة', 'أربعمائة', 'خمسمائة',
  'ستمائة', 'سبعمائة', 'ثمانمائة', 'تسعمائة'];
function arUnder1000(n: number): string {
  const parts: string[] = [];
  if (n >= 100) parts.push(AR_HUNDREDS[Math.floor(n / 100)]);
  const r = n % 100;
  if (r > 0 && r < 20) parts.push(AR_ONES[r]);
  else if (r >= 20) {
    if (r % 10) parts.push(AR_ONES[r % 10]);
    parts.push(AR_TENS[Math.floor(r / 10)]);
  }
  return parts.join(' و');
}
function arWords(n: number): string {
  if (n === 0) return 'صفر';
  const parts: string[] = [];
  const millions = Math.floor(n / 1_000_000);
  const thousands = Math.floor((n % 1_000_000) / 1000);
  const rest = n % 1000;
  if (millions === 1) parts.push('مليون');
  else if (millions === 2) parts.push('مليونان');
  else if (millions > 0) parts.push(`${arUnder1000(millions)} ملايين`);
  if (thousands === 1) parts.push('ألف');
  else if (thousands === 2) parts.push('ألفان');
  else if (thousands > 0 && thousands < 11)
    parts.push(`${arUnder1000(thousands)} آلاف`);
  else if (thousands > 0) parts.push(`${arUnder1000(thousands)} ألف`);
  if (rest > 0) parts.push(arUnder1000(rest));
  return parts.join(' و');
}
const FR_ONES = ['', 'un', 'deux', 'trois', 'quatre', 'cinq', 'six', 'sept',
  'huit', 'neuf', 'dix', 'onze', 'douze', 'treize', 'quatorze', 'quinze',
  'seize', 'dix-sept', 'dix-huit', 'dix-neuf'];
const FR_TENS = ['', '', 'vingt', 'trente', 'quarante', 'cinquante', 'soixante',
  'soixante', 'quatre-vingt', 'quatre-vingt'];
function frUnder100(n: number): string {
  if (n < 20) return FR_ONES[n];
  const t = Math.floor(n / 10); const r = n % 10;
  if (t === 7 || t === 9) {
    const base = FR_TENS[t];
    return r === 1 && t === 7 ? `${base} et onze` : `${base}-${FR_ONES[10 + r]}`;
  }
  if (r === 0) return t === 8 ? 'quatre-vingts' : FR_TENS[t];
  if (r === 1 && t !== 8) return `${FR_TENS[t]} et un`;
  return `${FR_TENS[t]}-${FR_ONES[r]}`;
}
function frUnder1000(n: number): string {
  const h = Math.floor(n / 100); const r = n % 100;
  const head = h === 0 ? '' : h === 1 ? 'cent'
    : `${FR_ONES[h]} cent${r === 0 ? 's' : ''}`;
  return [head, r ? frUnder100(r) : ''].filter(Boolean).join(' ');
}
function frWords(n: number): string {
  if (n === 0) return 'zéro';
  const parts: string[] = [];
  const millions = Math.floor(n / 1_000_000);
  const thousands = Math.floor((n % 1_000_000) / 1000);
  const rest = n % 1000;
  if (millions > 0)
    parts.push(`${frUnder1000(millions)} million${millions > 1 ? 's' : ''}`);
  if (thousands === 1) parts.push('mille');
  else if (thousands > 0) parts.push(`${frUnder1000(thousands)} mille`);
  if (rest > 0) parts.push(frUnder1000(rest));
  return parts.join(' ');
}
export function amountInWords(amount: number): string {
  const whole = Math.floor(Math.abs(amount));
  const cents = Math.round((Math.abs(amount) - whole) * 100);
  const fr = isFr();
  if (fr) {
    return `${frWords(whole)} dinars${cents ? ` et ${frWords(cents)} centimes` : ''}`;
  }
  return `${arWords(whole)} دينار${cents ? ` و${arWords(cents)} سنتيم` : ''}`;
}

export interface InvoiceSheetLine {
  description: string; kind?: string; qty: number; unitPrice: number;
  tvaRate?: number; amount: number;
}

/** Professional A4 invoice (facture): header, customer/vehicle, lines table,
    totals, amount in words, signature footer. Exactly 210×297mm. */
export function InvoiceSheet({ workshop, logo, contact, number, date, customer,
  customerDetail, vehicle, vehicleDetail, lines, totalHt, tvaServices = 0,
  tvaGoods = 0, totalTtc, paid = 0, remaining, title, partyLabel,
  showPaid = true }: {
  workshop: string; logo?: string | null; contact?: string; number: string; date: string;
  customer: string; customerDetail?: string; vehicle?: string;
  vehicleDetail?: string; lines: InvoiceSheetLine[]; totalHt: number;
  tvaServices?: number; tvaGoods?: number; totalTtc: number;
  paid?: number; remaining?: number;
  /** Facture title / party heading overrides (purchase invoice reuse). */
  title?: string; partyLabel?: string; showPaid?: boolean;
}) {
  const rem = remaining ?? Math.max(0, totalTtc - paid);
  return (
    <div className="gm-a4 gm-facture">
      <header className="gm-facture__head">
        <div className="gm-print-brand">
          {logo && <img className="gm-print-logo" src={logo} alt="" />}
          <div>
            <h1>{workshop}</h1>
            {contact && <div className="gm-facture__contact">{contact}</div>}
          </div>
        </div>
        <div className="gm-facture__title">
          <strong>{title ?? T('فاتورة')}</strong>
          <span>{T('رقم')} <bdi dir="ltr">{number}</bdi></span>
          <span>{T('التاريخ')} <bdi dir="ltr">{date}</bdi></span>
        </div>
      </header>
      <section className="gm-facture__parties">
        <div>
          <h2>{partyLabel ?? T('الزبون')}</h2>
          <b>{customer}</b>
          {customerDetail && <div>{customerDetail}</div>}
        </div>
        {vehicle && <div>
          <h2>{T('السيارة')}</h2>
          <b>{vehicle}</b>
          {vehicleDetail && <div>{vehicleDetail}</div>}
        </div>}
      </section>
      <table className="gm-facture__lines">
        <thead><tr>
          <th>{T('البيان')}</th>
          <th className="num">{T('الكمية')}</th>
          <th className="num">{T('سعر الوحدة HT')}</th>
          <th className="num">TVA</th>
          <th className="num">{T('المبلغ HT')}</th>
        </tr></thead>
        <tbody>
          {lines.map((l, i) => (
            <tr key={i}>
              <td>{l.description}
                {l.kind && <span className="gm-facture__kind"> · {l.kind}</span>}</td>
              <td className="num">{l.qty}</td>
              <td className="num"><Money value={l.unitPrice} /></td>
              <td className="num">{l.tvaRate ? `${l.tvaRate}%` : '—'}</td>
              <td className="num"><Money value={l.amount} /></td>
            </tr>
          ))}
        </tbody>
      </table>
      <div className="gm-facture__bottom">
        <div className="gm-facture__words">
          {T('أُوقفت هذه الفاتورة بمبلغ:')} <b>{amountInWords(totalTtc)}</b>
        </div>
        <table className="gm-facture__totals"><tbody>
          <tr><td>{T('المجموع HT')}</td>
            <td className="num"><Money value={totalHt} /></td></tr>
          {tvaServices > 0 && <tr><td>{T('TVA خدمات')}</td>
            <td className="num"><Money value={tvaServices} /></td></tr>}
          {tvaGoods > 0 && <tr><td>{T('TVA سلع')}</td>
            <td className="num"><Money value={tvaGoods} /></td></tr>}
          <tr className="gm-facture__ttc"><td>{T('المجموع TTC')}</td>
            <td className="num"><Money value={totalTtc} /></td></tr>
          {showPaid && <tr><td>{T('المدفوع')}</td>
            <td className="num"><Money value={paid} /></td></tr>}
          {showPaid && <tr><td>{T('المتبقي')}</td>
            <td className="num"><Money value={rem} /></td></tr>}
        </tbody></table>
      </div>
      <footer className="gm-facture__foot">
        <div>{T('شروط الدفع: عند الاستلام ما لم يُتفق على غير ذلك.')}</div>
        <div className="gm-facture__sign">
          <span>{T('التوقيع والختم')}</span>
        </div>
      </footer>
    </div>
  );
}
