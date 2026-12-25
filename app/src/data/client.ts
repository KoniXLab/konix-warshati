/* Data layer. The UI never touches tables: reads come from ui.* views and
   writes call api.* procedures. In Electron those run against the embedded
   PostgreSQL through IPC; in a plain browser a demo client with seed data
   keeps every screen previewable. */

export type Row = { id: string } & Record<string, any>;

export interface GarageClient {
  mode: 'electron' | 'demo';
  view(name: string): Promise<Row[]>;
  call(fn: string, args?: unknown[]): Promise<any>;
  backup(): Promise<string>;
  printPdf(title: string): Promise<void>;
  /** Save current print sheet as PDF (Tauri); null = cancelled/demo fallback. */
  savePdf(title: string): Promise<string | null>;
  /** Open a stored attachment with the OS default program (Windows). */
  openAttachment(path: string): Promise<void>;
  /** Store photo bytes, returns the relative path kept in the database. */
  savePhoto(name: string, data: ArrayBuffer): Promise<string>;
  /** Resolve a stored relative photo path to a displayable data URL. */
  readPhoto(path: string): Promise<string | null>;
}

/** Local calendar date (YYYY-MM-DD); toISOString() is UTC and can be a day off. */
export function localDateStr(d = new Date()): string {
  const pad = (n: number) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

declare global {
  interface Window {
    __TAURI__?: { core?: { invoke(cmd: string, args?: unknown): Promise<any> };
                  invoke?(cmd: string, args?: unknown): Promise<any> };
    __TAURI_INTERNALS__?: { invoke(cmd: string, args?: unknown): Promise<any> };
    garage?: {
      view(name: string): Promise<Row[]>;
      call(fn: string, args: unknown[]): Promise<any>;
      backup(): Promise<string>;
      status(): Promise<{ connected: boolean; error: string | null }>;
      printPdf(title: string): Promise<void>;
      savePdf?(title: string): Promise<string | null>;
      openAttachment?(path: string): Promise<void>;
      savePhoto?(name: string, data: ArrayBuffer): Promise<string>;
      readPhoto?(path: string): Promise<string | null>;
      listBackups?(): Promise<any[]>;
      previewRestore?(path: string | null): Promise<any>;
      restoreBackup?(path: string): Promise<any>;
      deleteBackup?(path: string): Promise<any>;
      openBackupFolder?(): Promise<any>;
    };
  }
}

function normalizeJobCard(r: any): any {
  if (!r || !Array.isArray(r.appointments)) return r;
  // A job can accumulate several appointments / work orders / invoices over
  // its life; the card shows the LATEST of each, not the first ever created.
  const latest = (rows: any[] | undefined, keys: string[]) =>
    [...(rows ?? [])].sort((a, b) => {
      for (const k of keys) {
        const av = a?.[k]; const bv = b?.[k];
        if (av == null && bv == null) continue;
        if (av == null) return -1;
        if (bv == null) return 1;
        if (av !== bv) return av < bv ? -1 : 1;
      }
      return 0;
    }).at(-1) ?? null;
  const wo = latest(r.work_orders, ['created_at', 'year', 'number']);
  return {
    ...r,
    appointment: latest(r.appointments, ['created_at', 'starts_at']),
    work_order: wo,
    services: wo?.services ?? [],
    parts: wo?.products ?? [],
    waiting_parts: r.parts_waiting ?? [],
    invoice: latest(r.invoices, ['created_at', 'year', 'number']),
    photos: r.attachments ?? [],
  };
}

class ElectronClient implements GarageClient {
  mode = 'electron' as const;
  view(name: string) { return window.garage!.view(name); }
  async call(fn: string, args: unknown[] = []) {
    const r = await window.garage!.call(fn, args);
    return fn === 'job_card' ? normalizeJobCard(r) : r;
  }
  backup() { return window.garage!.backup(); }
  printPdf(title: string) { return window.garage!.printPdf(title); }
  async savePdf(title: string) {
    if (window.garage?.savePdf) return window.garage.savePdf(title);
    window.print(); return null; // Electron without savePdf: print dialog fallback
  }
  async openAttachment(path: string) {
    if (window.garage?.openAttachment) return window.garage.openAttachment(path);
    throw new Error('GM_OPEN_UNAVAILABLE: openAttachment');
  }
  savePhoto(name: string, data: ArrayBuffer) {
    if (!window.garage?.savePhoto)
      return Promise.reject(new Error('GM_PHOTO_STORE_UNAVAILABLE: savePhoto'));
    return window.garage.savePhoto(name, data);
  }
  readPhoto(path: string) {
    if (/^(data:|blob:|https?:)/.test(path)) return Promise.resolve(path);
    return window.garage?.readPhoto ? window.garage.readPhoto(path) : Promise.resolve(null);
  }
}

/* Tauri shell: no preload bridge, so install the same window.garage shape
   backed by Tauri invoke. Everything downstream (ElectronClient, fallback,
   App status check) then runs unchanged. Uses the global bridge instead of
   @tauri-apps/api so the Electron/browser bundles gain no new dependency;
   the shell must enable withGlobalTauri (or __TAURI_INTERNALS__ suffices). */
function installTauriBridge(): void {
  if (typeof window === 'undefined' || window.garage) return;
  const invoke = window.__TAURI__?.core?.invoke
    ?? window.__TAURI__?.invoke
    ?? window.__TAURI_INTERNALS__?.invoke;
  if (!invoke) return;
  window.garage = {
    view: (name) => invoke('view', { name }),
    call: (fn, args) => invoke('call', { function: fn, args }),
    backup: () => invoke('backup'),
    status: () => invoke('status'),
    printPdf: (title) => invoke('print_pdf', { title }),
    savePdf: (title) => invoke('save_pdf', { title }),
    openAttachment: (path) => invoke('open_attachment', { path }),
    // ArrayBuffer is not JSON-serializable over invoke; send byte array.
    savePhoto: (name, data) =>
      invoke('save_photo', { name, data: Array.from(new Uint8Array(data)) }),
    readPhoto: (path) => invoke('read_photo', { path }),
    listBackups: () => invoke('list_backups'),
    previewRestore: (path) => invoke('preview_restore', { path }),
    restoreBackup: (path) => invoke('restore_backup', { path }),
    deleteBackup: (path) => invoke('delete_backup', { path }),
    openBackupFolder: () => invoke('open_backup_folder'),
  };
}

/* ---------------- demo client (browser preview only) ---------------- */
const uid = () => Math.random().toString(36).slice(2, 10);
/** SHA-256 hex of a string (demo admin-password hash; never store plaintext). */
async function sha256Hex(text: string): Promise<string> {
  const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  return [...new Uint8Array(buf)].map(b => b.toString(16).padStart(2, '0')).join('');
}
const today = localDateStr();
/** Local date offset from today (demo seed: overdue/tomorrow/old debt). */
const relDay = (n: number) => {
  const d = new Date(); d.setDate(d.getDate() + n); return localDateStr(d);
};

const seed: Record<string, Row[]> = {
  dashboard_today: [{
    id: 'dash', repairs_in_progress: 2, waiting_for_part: 1, ready_not_delivered: 1,
    scheduled_today: 2, cash_in_today: 96000, cash_out_today: 11500,
    customer_debt: 51804, workers_present: 3, workers_absent: 1, alerts_count: 6,
  }],
  current_repairs: [
    { id: 'wo1', job_id: 'job1', customer_id: 'c1', vehicle_id: 'v1', number: 41, year: 2026, status: 'in_repair', priority: 'normal', customer_name: 'أمين ب.', make: 'Renault', model: 'Symbol', plate: '12345-116-16', workers: 'سفيان, وليد', total_ht: 11600, received_at: `${today}T08:30:00`, parts_waiting_count: 0, customer_phone: '0550 12 34 56' },
    { id: 'wo2', job_id: null, customer_id: 'c3', vehicle_id: 'v3', number: 42, year: 2026, status: 'waiting_part', priority: 'normal', customer_name: 'محمد ل.', make: 'Dacia', model: 'Logan', plate: '67890-115-16', workers: 'سفيان', total_ht: 8500, received_at: `${relDay(-1)}T10:15:00`, parts_waiting_count: 2, customer_phone: '0661 98 76 54' },
    { id: 'wo3', job_id: null, customer_id: 'c3', vehicle_id: 'v3', number: 40, year: 2026, status: 'ready', priority: 'urgent', customer_name: 'يوسف م.', make: 'Renault', model: 'Clio', plate: '11111-114-16', workers: 'نبيل', total_ht: 22000, received_at: `${today}T09:05:00`, parts_waiting_count: 0, customer_phone: '0770 11 22 33' },
  ],
  scheduled_repairs: [
    { id: 'ap0', job_id: null, customer_id: 'c1', vehicle_id: 'v1', starts_at: `${relDay(-1)}T09:00:00`, duration_minutes: 120, reason: 'فحص فرامل', priority: 'normal', status: 'booked', postponements: 1, customer_name: 'أمين ب.', make: 'Renault', model: 'Symbol', plate: '12345-116-16' },
    { id: 'ap1', job_id: 'job2', customer_id: 'c2', vehicle_id: 'v2', starts_at: `${today}T10:30:00`, duration_minutes: 180, reason: 'تغيير زيت وفلاتر', priority: 'normal', status: 'booked', postponements: 0, customer_name: 'خالد س.', make: 'Peugeot', model: '208', plate: '22222-116-16' },
    { id: 'ap2', job_id: null, customer_id: 'c3', vehicle_id: 'v3', starts_at: `${today}T13:00:00`, duration_minutes: null, reason: 'كليماتيزور', priority: 'urgent', status: 'booked', postponements: 2, customer_name: 'رشيد ع.', make: 'Hyundai', model: 'Accent', plate: '33333-115-16' },
    { id: 'ap3', job_id: null, customer_id: 'c2', vehicle_id: 'v2', starts_at: `${relDay(1)}T08:30:00`, duration_minutes: 240, reason: 'حزام توزيع', priority: 'normal', status: 'booked', postponements: 0, customer_name: 'خالد س.', make: 'Peugeot', model: '208', plate: '22222-116-16' },
  ],
  alerts: [
    { id: 'al1', kind: 'negative_stock', entity_id: 'p1', detail: 'فلتر زيت: -2' },
    { id: 'al2', kind: 'low_stock', entity_id: 'p4', detail: 'حزام توزيع: 1' },
    { id: 'al3', kind: 'missing_checkout', entity_id: 'w1', detail: '2026-12-14' },
    { id: 'al4', kind: 'ready_not_delivered', entity_id: 'wo3', detail: '11111-114-16' },
    { id: 'al5', kind: 'old_unpaid_invoice', entity_id: 'i3', detail: '2026/38: 45000' },
    { id: 'al6', kind: 'overdue_appointment', entity_id: 'ap0', detail: '12345-116-16' },
  ],
  stock: [
    { id: 'p1', name: 'فلتر زيت', sku: 'OF-1', sale_price: 800, unit_cost: 530, balance: -2, min_stock: 2, stock_value: -1060, is_negative: true, is_low: true },
    { id: 'p2', name: 'طقم فرامل', sku: 'BR-7', sale_price: 6500, unit_cost: 4200, balance: 6, min_stock: 2, stock_value: 25200, is_negative: false, is_low: false },
    { id: 'p3', name: 'زيت محرك 5W40 (لتر)', sku: 'OIL-5', sale_price: 900, unit_cost: 610, balance: 48, min_stock: 10, stock_value: 29280, is_negative: false, is_low: false },
    { id: 'p4', name: 'حزام توزيع', sku: 'TB-2', sale_price: 4500, unit_cost: 3000, balance: 1, min_stock: 4, stock_value: 3000, is_negative: false, is_low: true },
  ],
  customer_balances: [
    { id: 'c0', name: '<زبون>', phone: null, email: null, customer_type: 'walk_in', photo_path: null, debt: 0 },
    { id: 'c1', name: 'أمين ب.', phone: '0550000000', email: 'amine@example.dz', customer_type: 'regular', photo_path: null, debt: 6804 },
    { id: 'c2', name: 'خالد س.', phone: '0661111111', email: null, customer_type: 'walk_in', photo_path: null, debt: 0 },
    { id: 'c3', name: 'يوسف م.', phone: '0772222222', email: 'youcef@example.dz', customer_type: 'regular', photo_path: null, debt: 45000 },
  ],
  vehicles: [
    { id: 'v0', customer_id: 'c0', customer_name: '<زبون>', make: '<سيارة>', model: '', plate: '', year: null, vin: null, color: null },
    { id: 'v1', customer_id: 'c1', customer_name: 'أمين ب.', make: 'Renault', model: 'Symbol', plate: '12345-116-16', year: 2019, vin: 'VF1ABC12345678901', color: 'رمادي' },
    { id: 'v2', customer_id: 'c2', customer_name: 'خالد س.', make: 'Peugeot', model: '208', plate: '22222-116-16', year: 2021, vin: 'VF3XYZ98765432109', color: 'أبيض' },
    { id: 'v3', customer_id: 'c3', customer_name: 'يوسف م.', make: 'Renault', model: 'Clio', plate: '11111-114-16', year: 2018, vin: null, color: 'أزرق' },
  ],
  jobs: [
    { id: 'job1', number: 41, year: 2026, status: 'in_repair', customer_id: 'c1', customer_name: 'أمين ب.', customer_type: 'regular', vehicle_id: 'v1', make: 'Renault', model: 'Symbol', plate: '12345-116-16', appointment_id: null, work_order_id: 'wo1', invoice_id: 'i1', appointments_count: 0, work_orders_count: 1, parts_waiting_count: 1, invoice_remaining: 6804, photos_count: 1, created_at: `${today}T08:30:00` },
    { id: 'job2', number: 42, year: 2026, status: 'booked', customer_id: 'c2', customer_name: 'خالد س.', customer_type: 'walk_in', vehicle_id: 'v2', make: 'Peugeot', model: '208', plate: '22222-116-16', appointment_id: 'ap1', work_order_id: null, invoice_id: null, appointments_count: 1, work_orders_count: 0, parts_waiting_count: 0, invoice_remaining: 0, photos_count: 0, created_at: `${today}T08:00:00` },
  ],
  worker_today: [
    { id: 'w1', name: 'سفيان', phone: '0552222222', status: 'present', check_in: `${today}T08:02:00`, check_out: null, overtime_hours: 0, pay_type: 'monthly', pay_rate: 60000, overtime_hourly: 500 },
    { id: 'w2', name: 'وليد', phone: null, status: 'present', check_in: `${today}T07:58:00`, check_out: `${today}T17:40:00`, overtime_hours: 1.5, pay_type: 'monthly', pay_rate: 55000, overtime_hourly: 450 },
    { id: 'w3', name: 'نبيل', phone: null, status: 'present', check_in: `${today}T08:15:00`, check_out: `${today}T16:05:00`, overtime_hours: 0, pay_type: 'monthly', pay_rate: 50000, overtime_hourly: 400 },
    { id: 'w4', name: 'عمر', phone: null, status: 'absent', check_in: null, check_out: null, overtime_hours: null, pay_type: 'monthly', pay_rate: 45000, overtime_hourly: 350 },
  ],
  invoice_balances: [
    { id: 'i1', number: 42, year: 2026, work_order_id: 'wo1', customer_id: 'c1', customer_name: 'أمين ب.', status: 'approved', with_tva: true, total_ht: 11600, tva_services_amount: 900, tva_goods_amount: 304, total_ttc: 12804, paid: 6000, remaining: 6804, issued_at: `${today}T09:00:00` },
    { id: 'i2', number: 43, year: 2026, work_order_id: 'wo3', customer_id: 'c3', customer_name: 'يوسف م.', status: 'draft', with_tva: false, total_ht: 22000, tva_services_amount: 0, tva_goods_amount: 0, total_ttc: 22000, paid: 0, remaining: 22000, issued_at: null },
    { id: 'i3', number: 38, year: 2026, work_order_id: null, customer_id: 'c3', customer_name: 'يوسف م.', status: 'approved', with_tva: false, total_ht: 60000, tva_services_amount: 0, tva_goods_amount: 0, total_ttc: 60000, paid: 15000, remaining: 45000, issued_at: `${relDay(-45)}T10:00:00` },
  ],
  services: [
    { id: 'svc1', name_ar: 'تغيير فرامل أمامية', name_fr: 'Freins avant', default_price: 10000 },
    { id: 'svc2', name_ar: 'تغيير زيت وفلاتر', name_fr: 'Vidange', default_price: 3500 },
    { id: 'svc3', name_ar: 'فحص كليماتيزور', name_fr: 'Climatisation', default_price: 5000 },
  ],
  suppliers: [
    { id: 'sup1', name: 'مورد القطع', phone: '0551111111' },
    { id: 'sup2', name: 'قطع الغيار الجنوب', phone: '0663333333' },
  ],
  purchases: [
    { id: 'pur1', number: 12, year: 2026, supplier_id: 'sup1', supplier_name: 'مورد القطع', purchased_on: today, total: 5000, status: 'recorded', items_count: 1 },
  ],
  purchase_items: [
    { id: 'puri1', purchase_id: 'pur1', product_id: 'p1', product_name: 'فلتر زيت', quantity: 10, unit_cost: 500 },
  ],
  sales: [
    { id: 'sal1', number: 31, year: 2026, customer_id: 'c2', customer_name: 'خالد س.', sold_on: today, total: 2400, total_cost: 1590, status: 'recorded', items_count: 1 },
  ],
  sale_items: [
    { id: 'sali1', sale_id: 'sal1', product_id: 'p3', product_name: 'زيت محرك 5W40 (لتر)', quantity: 3, unit_price: 800 },
  ],
  expense_categories: [
    { id: 'ec1', name: 'كراء', is_active: true, sort_order: 1, usage_count: 1 },
    { id: 'ec2', name: 'كهرباء وماء', is_active: true, sort_order: 2, usage_count: 1 },
    { id: 'ec3', name: 'وقود ونقل', is_active: true, sort_order: 3, usage_count: 1 },
    { id: 'ec4', name: 'قطع غيار ومستهلكات', is_active: true, sort_order: 4, usage_count: 0 },
    { id: 'ec5', name: 'صيانة معدات', is_active: true, sort_order: 5, usage_count: 0 },
    { id: 'ec6', name: 'أجور ومكافآت', is_active: true, sort_order: 6, usage_count: 0 },
    { id: 'ec7', name: 'ضرائب ورسوم', is_active: true, sort_order: 7, usage_count: 0 },
    { id: 'ec8', name: 'هاتف وإنترنت', is_active: true, sort_order: 8, usage_count: 0 },
    { id: 'ec9', name: 'أخرى', is_active: true, sort_order: 9, usage_count: 0 },
  ],
  expenses: [
    { id: 'exp1', category_id: 'ec2', category: 'كهرباء وماء', spent_on: today, amount: 3500, notes: null },
    { id: 'exp2', category_id: 'ec3', category: 'وقود ونقل', spent_on: today, amount: 2000, notes: 'نقل قطع' },
    { id: 'exp3', category_id: 'ec1', category: 'كراء', spent_on: `${today.slice(0, 8)}01`, amount: 40000, notes: null },
  ],
  attachments: [
    { id: 'att1', owner_type: 'work_order', owner_id: 'wo1', owner_label: '2026/41', file_path: 'photos/clio-before.jpg', mime_type: 'image/jpeg', size_bytes: 482000, sha256: 'a'.repeat(64), description: 'قبل الإصلاح', created_at: `${today}T08:40:00` },
    { id: 'att2', owner_type: 'job', owner_id: 'job1', owner_label: '2026/41 — أمين ب.', file_path: 'photos/facture-fournisseur.pdf', mime_type: 'application/pdf', size_bytes: 128000, sha256: 'b'.repeat(64), description: 'فاتورة مورد', created_at: `${today}T09:10:00` },
    { id: 'att3', owner_type: 'customer', owner_id: 'c1', owner_label: 'أمين ب.', file_path: 'photos/carte-grise.docx', mime_type: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document', size_bytes: 42000, sha256: 'c'.repeat(64), description: 'وثيقة الزبون', created_at: `${today}T09:20:00` },
  ],
  settings: [{
    id: 'settings', workshop_name: 'ورشة النور', rc: '', nif: '', nis: '', language: 'ar',
    tva_services: 9, tva_goods: 19, week_start: 6, backup_destination: '', backup_keep: 14,
    work_days_per_week: 6, work_start: '08:00', work_end: '16:00',
    late_coeff: 1.25, overtime_coeff: 1.25, tolerance_minutes: 15, logo_data: null,
  }],
  report_monthly: [
    { id: 'rm1', month: `${today.slice(0, 8)}01`, invoiced_ht: 11600, invoiced_ttc: 12804, cash_in: 96000, cash_out: 11500, purchases_total: 5000, sales_total: 2400, sales_margin: 810, expenses_total: 3500, worker_taken: 20000 },
  ],
  worker_statements: [
    { id: 'ws1', worker_id: 'w1', worker_name: 'سفيان', month: `${today.slice(0, 8)}01`, pay_type: 'monthly', monthly_salary: 60000, paid_days: 2, base_amount: 4444.44, absence_deduction: 0, late_deduction: 0, overtime_hours: 1.75, overtime_amount: 607.64, bonuses: 5000, service_earnings: 2000, taken: 20000, remaining: -7947.92 },
  ],
  audit_trail: [
    { id: 'ev9', seq: 9, event_type: 'customer.payment_recorded', entity_type: 'customer', entity_id: 'c1', payload: { amount: 5000, method: 'cash' }, created_at: `${today}T11:20:00` },
    { id: 'ev8', seq: 8, event_type: 'work_order.service_added', entity_type: 'work_order', entity_id: 'wo1', payload: { description: 'تغيير حزام التوزيع', price: 6500 }, created_at: `${today}T10:45:00` },
    { id: 'ev7', seq: 7, event_type: 'worker.money_taken', entity_type: 'worker', entity_id: 'w1', payload: { amount: 20000, kind: 'advance', method: 'cash' }, created_at: `${today}T10:10:00` },
    { id: 'ev6', seq: 6, event_type: 'stock.adjusted', entity_type: 'product', entity_id: 'p1', payload: { delta: -2, balance: 6 }, created_at: `${today}T09:40:00` },
    { id: 'ev5', seq: 5, event_type: 'vehicle.created', entity_type: 'vehicle', entity_id: 'v2', payload: { plate: '22222-116-16' }, created_at: `${today}T09:15:00` },
    { id: 'ev4', seq: 4, event_type: 'customer.created', entity_type: 'customer', entity_id: 'c2', payload: { name: 'خالد س.', phone: '0550 12 34 56' }, created_at: `${today}T09:05:00` },
    { id: 'ev3', seq: 3, event_type: 'invoice.approved', entity_type: 'invoice', entity_id: 'i1', payload: { number: 42, total_ttc: 12804 }, created_at: `${today}T09:00:00` },
    { id: 'ev2', seq: 2, event_type: 'work_order.started', entity_type: 'work_order', entity_id: 'wo1', payload: { number: 41, year: 2026 }, created_at: `${today}T08:30:00` },
    { id: 'ev1', seq: 1, event_type: 'appointment.created', entity_type: 'appointment', entity_id: 'ap1', payload: { starts_at: `${today}T10:30:00` }, created_at: `${today}T08:00:00` },
  ],
  appointments_all: [],
  repairs_ongoing: [],
  repairs_scheduled_today: [],
  repairs_done: [],
  repairs_delivered_today: [
    { id: 'wo0', job_id: null, customer_id: 'c2', vehicle_id: 'v2', number: 39, year: 2026, status: 'delivered', priority: 'normal', customer_name: 'خالد س.', make: 'Peugeot', model: '208', plate: '22222-116-16', workers: 'وليد', total_ht: 3500, delivered_at: `${today}T11:00:00` },
  ],
};

class DemoClient implements GarageClient {
  mode = 'demo' as const;
  private data = structuredClone(seed);
  constructor() {
    try {
      const logo = localStorage.getItem('gm-logo');
      if (logo) (this.data.settings[0] as any).logo_data = logo;
    } catch { /* private mode */ }
  }
  private photoStore = new Map<string, string>([
    // Seed attachment resolves in browser preview instead of a broken img.
    ['photos/clio-before.jpg',
     'data:image/svg+xml;utf8,' + encodeURIComponent(
       '<svg xmlns="http://www.w3.org/2000/svg" width="320" height="240">'
       + '<rect width="320" height="240" fill="#dbeafe"/>'
       + '<rect x="40" y="120" width="240" height="55" rx="18" fill="#1e293b"/>'
       + '<circle cx="95" cy="180" r="24" fill="#0f172a"/>'
       + '<circle cx="225" cy="180" r="24" fill="#0f172a"/></svg>')],
  ]);
  private workerMoney = new Map<string, { bonuses: number; taken: number }>();
  // Demo lists behind worker_month_stats (seeded to match worker_statements:
  // سفيان bonus 5000, advance 20000, 2 absent days, 1.75 overtime hours).
  private workerBonuses: Row[] = [
    { id: 'wb1', worker_id: 'w1', earned_on: `${localDateStr().slice(0, 8)}01`, amount: 5000, notes: null },
  ];
  private workerPayments: Row[] = [
    { id: 'wp1', worker_id: 'w1', paid_on: `${localDateStr().slice(0, 8)}01`, amount: 20000, kind: 'advance', method: 'cash', notes: null },
  ];
  private attendanceLog: any[] = [
    { worker_id: 'w1', work_date: `${localDateStr().slice(0, 8)}01`, status: 'present', check_in: `${localDateStr().slice(0, 8)}01T08:00:00`, check_out: `${localDateStr().slice(0, 8)}01T18:00:00`, overtime_hours: 2 },
    { worker_id: 'w1', work_date: `${localDateStr().slice(0, 8)}02`, status: 'absent', check_in: null, check_out: null, overtime_hours: null },
    { worker_id: 'w1', work_date: `${localDateStr().slice(0, 8)}03`, status: 'absent', check_in: null, check_out: null, overtime_hours: null },
    ...seed.worker_today.filter(w => w.status).map(w => ({
      worker_id: w.id, work_date: localDateStr(), status: w.status,
      check_in: w.check_in, check_out: w.check_out, overtime_hours: w.overtime_hours })),
  ];
  private closedMonths = new Set<string>();
  private closedDays = new Set<string>(); // `${worker}:${date}` demo snapshots
  // Repair-window detail (services + parts by install status), demo only.
  private woServices: Row[] = [
    { id: 'wos1', work_order_id: 'wo1', service_id: 'svc1', description: 'تغيير فرامل أمامية', quantity: 1, customer_price: 10000, worker_id: 'w1', worker_name: 'سفيان', worker_fee: 2000 },
  ];
  private woParts: Row[] = [
    { id: 'wop1', work_order_id: 'wo1', product_id: 'p2', description: 'طقم فرامل', name: 'طقم فرامل', quantity: 1, unit_price: 6500, unit_cost: 4200, install_status: 'installed' },
    { id: 'wop2', work_order_id: 'wo1', product_id: 'p1', description: 'فلتر زيت', name: 'فلتر زيت', quantity: 2, unit_price: 800, unit_cost: 530, install_status: 'to_order' },
  ];

  /** Per-worker day-close preview (accrual rules, same as worker_month_stats). */
  private previewDayClose(date: string) {
    const cfg = this.data.settings[0] as any;
    const tol = Number(cfg.tolerance_minutes ?? 15);
    const mins = (t: string) => {
      const [h, m] = String(t).split(':').map(Number); return h * 60 + m;
    };
    const startM = mins(cfg.work_start ?? '08:00');
    const endM = mins(cfg.work_end ?? '16:00');
    const hoursPerDay = Math.max(1, (endM - startM) / 60);
    const workDaysMonth = (Number(cfg.work_days_per_week ?? 6) || 6) * 4 + 3;
    const clock = (iso: unknown) => {
      const d = new Date(String(iso ?? ''));
      return Number.isNaN(d.getTime()) ? null : d.getHours() * 60 + d.getMinutes();
    };
    const round2 = (v: number) => Math.round(v * 100) / 100;
    return this.data.worker_today.map(w => {
      const att = this.attendanceLog.find(
        a => a.worker_id === w.id && a.work_date === date);
      const recorded = !!att;
      const status = att?.status ?? 'absent';
      const paidDays = status === 'present' || status === 'paid_leave' ? 1
        : status === 'half_day' ? 0.5 : 0;
      const payRate = w.pay_rate != null ? Number(w.pay_rate) : 0;
      const dailyRate = w.pay_type === 'monthly' ? payRate / workDaysMonth
        : w.pay_type === 'daily' ? payRate : 0;
      const hourlyRate = dailyRate / hoursPerDay;
      const overtimeCoeff = w.overtime_coeff != null
        ? Number(w.overtime_coeff) : Number(cfg.overtime_coeff ?? 1.25);
      let late = 0, early = 0, ot = 0;
      if (status === 'present' || status === 'half_day') {
        const ci = clock(att?.check_in) ?? startM;
        const co = Math.max(clock(att?.check_out) ?? endM, ci);
        const overlap = Math.max(0, Math.min(co, endM) - Math.max(ci, startM));
        const missing = (endM - startM) - overlap;
        const deduction = status === 'half_day' ? 0 : Math.max(0, missing - tol);
        const lateMissing = ci >= endM ? missing
          : Math.max(0, Math.min(ci, endM) - startM);
        late = Math.min(deduction, Math.max(0, lateMissing - tol));
        early = deduction - late;
        ot = Math.max(0, co - Math.max(ci, endM + tol));
      }
      const earned = round2(paidDays * dailyRate);
      const lateDeduction = round2(((late + early) / 60)
        * hourlyRate * Number(cfg.late_coeff ?? 1.25));
      const overtimeAmount = round2((ot / 60) * hourlyRate * overtimeCoeff);
      return {
        worker_id: w.id, worker_name: w.name, status, recorded,
        check_in: att?.check_in ?? null, check_out: att?.check_out ?? null,
        late_minutes: late, early_minutes: early, overtime_minutes: ot,
        paid_days: paidDays, earned_amount: earned,
        late_deduction: lateDeduction, overtime_amount: overtimeAmount,
        net_day: round2(earned - lateDeduction + overtimeAmount),
        already_closed: this.closedDays.has(`${w.id}:${date}`),
        month_closed: this.closedMonths.has(`${w.id}:${date.slice(0, 7)}`),
      };
    });
  }

  private newJob(customerId: string, vehicleId: string, status: string) {
    const cust = this.data.customer_balances.find(r => r.id === customerId);
    const veh = this.data.vehicles.find(r => r.id === vehicleId);
    const number = Math.max(0, ...this.data.jobs.map(j => Number(j.number))) + 1;
    const job: Row = { id: uid(), number, year: 2026, status,
      customer_id: customerId, customer_name: cust?.name ?? String(customerId),
      customer_type: cust?.customer_type ?? 'walk_in',
      vehicle_id: vehicleId, make: veh?.make ?? '', model: veh?.model ?? '',
      plate: veh?.plate ?? '', appointment_id: null, work_order_id: null,
      invoice_id: null, appointments_count: 0, work_orders_count: 0,
      parts_waiting_count: 0, invoice_remaining: 0, photos_count: 0,
      created_at: new Date().toISOString() };
    this.data.jobs.unshift(job);
    return job;
  }

  private ownerLabel(ownerType: string, ownerId: string): string {
    if (ownerType === 'customer')
      return this.data.customer_balances.find(r => r.id === ownerId)?.name ?? String(ownerId);
    if (ownerType === 'vehicle') {
      const v = this.data.vehicles.find(r => r.id === ownerId);
      return v ? `${v.make} ${v.model} — ${v.plate}` : String(ownerId);
    }
    if (ownerType === 'job') {
      const j = this.data.jobs.find(r => r.id === ownerId);
      return j ? `${j.year}/${j.number} — ${j.customer_name}` : String(ownerId);
    }
    const wo = [...this.data.current_repairs, ...this.data.repairs_delivered_today]
      .find(r => r.id === ownerId);
    return wo ? `${wo.year}/${wo.number}` : String(ownerId);
  }
  async view(name: string) {
    // Derived tab views, mirroring the ui.* views of migration 007.
    // Scheduled = still booked/arrived: a started appointment disappears.
    const scheduled = () => this.data.scheduled_repairs.filter(
      r => ['booked', 'arrived'].includes(r.status));
    if (name === 'appointments_all')
      return structuredClone(this.data.scheduled_repairs);
    if (name === 'scheduled_repairs')
      return structuredClone(scheduled());
    if (name === 'repairs_ongoing')
      return structuredClone(this.data.current_repairs.filter(
        r => ['open', 'in_repair', 'waiting_part'].includes(r.status)));
    if (name === 'repairs_scheduled_today')
      return structuredClone(scheduled().filter(
        r => localDateStr(new Date(r.starts_at)) === localDateStr()));
    if (name === 'repairs_done')
      return structuredClone(this.data.current_repairs.filter(r => r.status === 'ready'));
    if (name === 'expense_categories')
      return structuredClone([...this.data.expense_categories]
        .sort((a, b) => Number(a.sort_order) - Number(b.sort_order))
        .map(c => ({ ...c, usage_count: this.data.expenses
          .filter(e => e.category_id === c.id).length })));
    return structuredClone(this.data[name] ?? []);
  }
  async call(fn: string, args: unknown[] = []): Promise<any> {
    const log = (type: string) => this.data.audit_trail.unshift({
      id: uid(), seq: (this.data.audit_trail[0]?.seq ?? 0) + 1, event_type: type,
      entity_type: fn, entity_id: uid(), payload: { args }, created_at: new Date().toISOString(),
    });
    switch (fn) {
      case 'create_appointment': {
        const [customer, vehicle, startsAt, duration, reason, priority] = args as any[];
        const cust = this.data.customer_balances.find(r => r.id === customer);
        const veh = this.data.vehicles.find(r => r.id === vehicle);
        // First appointment opens the job card (بطاقة المهمة).
        const job = this.newJob(customer, vehicle, 'booked');
        const row = { id: uid(), job_id: job.id, customer_id: customer, vehicle_id: vehicle,
          starts_at: startsAt, duration_minutes: duration, reason,
          priority, status: 'booked', postponements: 0,
          customer_name: cust?.name ?? customer, make: veh?.make ?? '',
          model: veh?.model ?? '', plate: veh?.plate ?? '' };
        job.appointment_id = row.id; job.appointments_count = Number(job.appointments_count ?? 0) + 1;
        this.data.scheduled_repairs.push(row); log('appointment.created');
        return { id: row.id, job_id: job.id, overlap: 0 };
      }
      case 'postpone_appointment': {
        const [id, when] = args as any[];
        const a = this.data.scheduled_repairs.find(r => r.id === id);
        if (a) { a.starts_at = when; a.postponements += 1; }
        log('appointment.postponed'); return null;
      }
      case 'start_repair': {
        const [customer, vehicle, workerIds, appointmentId, priority] = args as any[];
        const cust = this.data.customer_balances.find(r => r.id === customer);
        const veh = this.data.vehicles.find(r => r.id === vehicle);
        const appt = this.data.scheduled_repairs.find(r => r.id === appointmentId);
        // Reuse the appointment's job card; a walk-in repair opens a new one.
        let job = this.data.jobs.find(j => j.id === appt?.job_id);
        if (!job) job = this.newJob(customer, vehicle, 'in_repair');
        const number = Math.max(0, ...this.data.current_repairs.map(r => Number(r.number))) + 1;
        const workerNames = (workerIds ?? [])
          .map((id: string) => this.data.worker_today.find(w => w.id === id)?.name)
          .filter(Boolean).join(', ');
        const row = { id: uid(), job_id: job.id, customer_id: customer, vehicle_id: vehicle,
          number, year: 2026, status: 'in_repair', priority: priority ?? 'normal',
          customer_name: cust?.name ?? appt?.customer_name ?? customer,
          make: veh?.make ?? appt?.make ?? '', model: veh?.model ?? appt?.model ?? '',
          plate: veh?.plate ?? appt?.plate ?? '', workers: workerNames, total_ht: 0 };
        job.work_order_id = row.id; job.status = 'in_repair';
        job.work_orders_count = Number(job.work_orders_count ?? 0) + 1;
        if (appt) { appt.status = 'in_repair'; }
        this.data.current_repairs.unshift(row); log('work_order.started');
        return { id: row.id, job_id: job.id, number, year: 2026 };
      }
      case 'set_work_order_status': {
        const [id, status] = args as any[];
        const w = this.data.current_repairs.find(r => r.id === id);
        if (status === 'delivered') {
          // No delivery before invoice approval; debt after approval is fine.
          const job = this.data.jobs.find(j => j.work_order_id === id);
          const inv = this.data.invoice_balances.find(r =>
            r.id === job?.invoice_id || r.work_order_id === id);
          if (inv?.status !== 'approved')
            throw new Error('GM_INVOICE_NOT_APPROVED: invoice must be reviewed and approved before delivery');
        }
        if (w) w.status = status;
        if (status === 'delivered') {
          this.data.current_repairs = this.data.current_repairs.filter(r => r.id !== id);
          if (w) this.data.repairs_delivered_today.unshift(
            { ...w, delivered_at: new Date().toISOString() });
        }
        log('work_order.status'); return null;
      }
      case 'reopen_work_order': {
        const [id] = args as any[];
        const w = [...this.data.current_repairs,
                   ...this.data.repairs_delivered_today].find(r => r.id === id);
        if (!w || !['ready', 'delivered'].includes(w.status))
          throw new Error('GM_NOT_REOPENABLE: only ready/delivered can resume');
        this.data.repairs_delivered_today =
          this.data.repairs_delivered_today.filter(r => r.id !== id);
        if (!this.data.current_repairs.some(r => r.id === id)) {
          const { delivered_at, ...rest } = w;
          this.data.current_repairs.unshift(rest);
        }
        const row = this.data.current_repairs.find(r => r.id === id)!;
        row.status = 'in_repair'; delete row.delivered_at;
        const job = this.data.jobs.find(j => j.work_order_id === id);
        if (job) job.status = 'in_repair';
        log('work_order.reopened'); return 'in_repair';
      }
      case 'record_purchase': {
        const [supplierId, items] = args as any[];
        let total = 0;
        for (const it of items ?? []) {
          const prod = this.data.stock.find(r => r.id === it.product_id);
          const qty = Number(it.quantity); const cost = Number(it.unit_cost);
          total += qty * cost;
          if (prod) {
            prod.balance = Number(prod.balance) + qty;
            prod.unit_cost = cost;
            if (it.sale_price != null) prod.sale_price = Number(it.sale_price);
            prod.is_negative = prod.balance < 0;
            prod.is_low = prod.balance <= Number(prod.min_stock ?? 0);
            prod.stock_value = prod.balance * cost;
          }
        }
        const sup = this.data.suppliers.find(r => r.id === supplierId);
        const number = Math.max(0, ...this.data.purchases.map(r => Number(r.number))) + 1;
        const row = { id: uid(), number, year: 2026, supplier_id: supplierId,
          supplier_name: sup?.name ?? '', purchased_on: localDateStr(), total, status: 'recorded',
          items_count: (items ?? []).length };
        this.data.purchases.unshift(row);
        for (const it of items ?? []) {
          const prod = this.data.stock.find(r => r.id === it.product_id);
          (this.data as any).purchase_items.unshift({ id: uid(), purchase_id: row.id,
            product_id: it.product_id, product_name: prod?.name ?? '',
            quantity: Number(it.quantity), unit_cost: Number(it.unit_cost) });
        }
        log('purchase.recorded');
        return { id: row.id, number, total };
      }
      case 'record_sale': {
        const [customerId, items, confirmNegative] = args as any[];
        // Same contract as the database: refuse first, confirm to proceed.
        for (const it of items ?? []) {
          const prod = this.data.stock.find(r => r.id === it.product_id);
          if (prod && Number(prod.balance) - Number(it.quantity) < 0 && !confirmNegative) {
            throw new Error(`GM_STOCK_NEGATIVE: ${prod.name} ${prod.balance} -> ${Number(prod.balance) - Number(it.quantity)}`);
          }
        }
        let total = 0; let totalCost = 0;
        for (const it of items ?? []) {
          const prod = this.data.stock.find(r => r.id === it.product_id);
          const qty = Number(it.quantity);
          const price = Number(it.unit_price ?? prod?.sale_price ?? 0);
          total += qty * price; totalCost += qty * Number(prod?.unit_cost ?? 0);
          if (prod) {
            prod.balance = Number(prod.balance) - qty;
            prod.is_negative = prod.balance < 0;
            prod.is_low = prod.balance <= Number(prod.min_stock ?? 0);
            prod.stock_value = prod.balance * Number(prod.unit_cost);
          }
        }
        const cust = this.data.customer_balances.find(r => r.id === customerId);
        const number = Math.max(0, ...this.data.sales.map(r => Number(r.number))) + 1;
        const row = { id: uid(), number, year: 2026, customer_id: customerId,
          customer_name: cust?.name ?? null, sold_on: localDateStr(), total, total_cost: totalCost,
          status: 'recorded', items_count: (items ?? []).length };
        this.data.sales.unshift(row);
        for (const it of items ?? []) {
          const prod = this.data.stock.find(r => r.id === it.product_id);
          (this.data as any).sale_items.unshift({ id: uid(), sale_id: row.id,
            product_id: it.product_id, product_name: prod?.name ?? '',
            quantity: Number(it.quantity),
            unit_price: Number(it.unit_price ?? prod?.sale_price ?? 0) });
        }
        log('sale.recorded');
        return { id: row.id, number, total };
      }
      case 'search': {
        const q = String(args[0] ?? '').trim().toLowerCase();
        if (!q) return [];
        const hit = (...vals: unknown[]) => vals.some(v => String(v ?? '').toLowerCase().includes(q));
        return [
          ...this.data.customer_balances.filter(r => hit(r.name, r.phone))
            .map(r => ({ kind: 'customer', id: r.id, title: r.name, detail: r.phone ?? '', screen: 'customers' })),
          ...this.data.vehicles.filter(r => hit(r.plate, r.make, r.model, r.customer_name))
            .map(r => ({ kind: 'vehicle', id: r.id, title: `${r.make} ${r.model} — ${r.plate}`, detail: r.customer_name ?? '', screen: 'customers' })),
          ...this.data.stock.filter(r => hit(r.name, r.sku))
            .map(r => ({ kind: 'product', id: r.id, title: r.name, detail: r.sku ?? '', screen: 'stock' })),
          ...this.data.worker_today.filter(r => hit(r.name))
            .map(r => ({ kind: 'worker', id: r.id, title: r.name, detail: '', screen: 'workers' })),
        ].slice(0, 20);
      }
      case 'update_settings': {
        const patch = (args[0] ?? {}) as Record<string, unknown>;
        Object.assign(this.data.settings[0], patch);
        if ('logo_data' in patch) {
          try {
            if (patch.logo_data) localStorage.setItem('gm-logo', String(patch.logo_data));
            else localStorage.removeItem('gm-logo');
          } catch { /* private mode */ }
        }
        log('settings.updated'); return null;
      }
      case 'register_attachment': {
        const [ownerType, ownerId, filePath, sha256, mime, size, description] = args as any[];
        const id = uid();
        this.data.attachments.unshift({ id, owner_type: ownerType, owner_id: ownerId,
          owner_label: this.ownerLabel(ownerType, ownerId), file_path: filePath, mime_type: mime,
          size_bytes: size, sha256, description, created_at: new Date().toISOString() });
        const job = this.data.jobs.find(j => j.id === ownerId || j.work_order_id === ownerId
          || j.appointment_id === ownerId);
        if (job) job.photos_count = Number(job.photos_count ?? 0) + 1;
        log('attachment.registered'); return id;
      }
      case 'upsert_expense_category': {
        const [id, name] = args as any[];
        const clean = String(name ?? '').trim();
        if (!clean) throw new Error('GM_CATEGORY_NAME_REQUIRED: name');
        const dup = this.data.expense_categories.find(c => c.id !== id
          && c.name.trim().toLowerCase() === clean.toLowerCase());
        if (dup) throw new Error('GM_CATEGORY_EXISTS: duplicate category');
        if (id) {
          const c = this.data.expense_categories.find(r => r.id === id);
          if (!c) throw new Error('GM_NOT_FOUND: expense category');
          c.name = clean;
          this.data.expenses.forEach(e => { if (e.category_id === id) e.category = clean; });
          log('expense_category.updated'); return id;
        }
        const row = { id: uid(), name: clean, is_active: true,
          sort_order: Math.max(0, ...this.data.expense_categories.map(c => Number(c.sort_order))) + 1,
          usage_count: 0 };
        this.data.expense_categories.push(row);
        log('expense_category.created'); return row.id;
      }
      case 'delete_expense_category': {
        const [id] = args as any[];
        if (this.data.expenses.some(e => e.category_id === id))
          throw new Error('GM_CATEGORY_IN_USE: category has expenses');
        this.data.expense_categories = this.data.expense_categories.filter(c => c.id !== id);
        log('expense_category.deleted'); return null;
      }
      case 'record_expense': {
        const [categoryId, amount, spentOn, notes] = args as any[];
        const cat = this.data.expense_categories.find(c => c.id === categoryId);
        if (!cat) throw new Error('GM_CATEGORY_NOT_FOUND: choose a predefined category');
        const row = { id: uid(), category_id: cat.id, category: cat.name,
          spent_on: spentOn ?? localDateStr(), amount: Number(amount), notes: notes ?? null };
        this.data.expenses.unshift(row);
        log('expense.recorded'); return row.id;
      }
      case 'upsert_worker': {
        const [id, name, phone] = args as any[];
        if (id) {
          const w = this.data.worker_today.find(r => r.id === id);
          if (!w) throw new Error('GM_NOT_FOUND: worker');
          Object.assign(w, { name: String(name).trim(), phone: phone ?? null });
          log('worker.updated'); return id;
        }
        const row = { id: uid(), name: String(name).trim(), phone: phone ?? null,
          status: null, check_in: null, check_out: null, overtime_hours: null };
        this.data.worker_today.push(row); log('worker.created');
        return row.id;
      }
      case 'set_worker_pay_rate': {
        const [worker, effectiveFrom, payType, rate, overtime, overtimeCoeff] = args as any[];
        const w = this.data.worker_today.find(r => r.id === worker);
        if (!w) throw new Error('GM_NOT_FOUND: worker');
        Object.assign(w, { pay_type: payType, pay_rate: Number(rate),
          overtime_hourly: Number(overtime ?? 0),
          overtime_coeff: overtimeCoeff != null ? Number(overtimeCoeff) : null,
          pay_effective_from: effectiveFrom });
        log('worker.pay_rate_set'); return uid();
      }
      case 'set_attendance': {
        const [worker, date, status, checkIn, checkOut] = args as any[];
        const w = this.data.worker_today.find(r => r.id === worker);
        if (!w) throw new Error('GM_NOT_FOUND: worker');
        if (this.closedDays.has(`${worker}:${String(date).slice(0, 10)}`))
          throw new Error('GM_DAY_CLOSED: day already closed for this worker');
        if (this.closedMonths.has(`${worker}:${String(date).slice(0, 7)}`))
          throw new Error('GM_MONTH_CLOSED: month already closed for this worker');
        Object.assign(w, { status, check_in: checkIn ?? null, check_out: checkOut ?? null,
          overtime_hours: status === 'present' || status === 'half_day' ? (w.overtime_hours ?? 0) : null });
        this.attendanceLog = this.attendanceLog.filter(
          a => !(a.worker_id === worker && a.work_date === String(date).slice(0, 10)));
        this.attendanceLog.push({ worker_id: worker,
          work_date: String(date).slice(0, 10), status,
          check_in: checkIn ?? null, check_out: checkOut ?? null,
          overtime_hours: w.overtime_hours });
        log('worker.attendance_set'); return uid();
      }
      case 'record_worker_bonus': {
        const [worker, amount, earnedOn, notes] = args as any[];
        const m = this.workerMoney.get(worker) ?? { bonuses: 0, taken: 0 };
        m.bonuses += Number(amount); this.workerMoney.set(worker, m);
        const row = { id: uid(), worker_id: worker,
          earned_on: earnedOn ?? localDateStr(), amount: Number(amount),
          notes: notes ?? null };
        this.workerBonuses.unshift(row);
        log('worker.bonus_earned'); return row.id;
      }
      case 'record_worker_payment': {
        const [worker, amount, kind, method, paidOn, notes] = args as any[];
        if (!['advance', 'payment'].includes(kind))
          throw new Error(`GM_WORKER_PAYMENT_KIND: ${kind}`);
        const m = this.workerMoney.get(worker) ?? { bonuses: 0, taken: 0 };
        m.taken += Number(amount); this.workerMoney.set(worker, m);
        const row = { id: uid(), worker_id: worker,
          paid_on: paidOn ?? localDateStr(), amount: Number(amount), kind,
          method: method ?? 'cash', notes: notes ?? null };
        this.workerPayments.unshift(row);
        log('worker.money_taken'); return row.id;
      }
      case 'admin_password_set': {
        try { return !!localStorage.getItem('gm-admin-hash'); }
        catch { return false; }
      }
      case 'verify_admin_password': {
        const [pw] = args as any[];
        let stored: string | null = null;
        try { stored = localStorage.getItem('gm-admin-hash'); } catch { /* ignore */ }
        if (!stored) return false;
        const [salt, hash] = stored.split(':');
        return (await sha256Hex(`${salt}:${String(pw ?? '')}`)) === hash;
      }
      case 'set_admin_password': {
        const [current, next] = args as any[];
        let stored: string | null = null;
        try { stored = localStorage.getItem('gm-admin-hash'); } catch { /* ignore */ }
        if (stored) {
          const [salt, hash] = stored.split(':');
          if ((await sha256Hex(`${salt}:${String(current ?? '')}`)) !== hash)
            throw new Error('GM_ADMIN_PASSWORD_WRONG: current password is wrong');
        }
        if (!next || String(next).length < 4)
          throw new Error('GM_ADMIN_PASSWORD_SHORT: at least 4 characters');
        const salt = uid() + uid();
        try {
          localStorage.setItem('gm-admin-hash',
            `${salt}:${await sha256Hex(`${salt}:${String(next)}`)}`);
        } catch { /* storage unavailable: demo only */ }
        log('admin.password_set'); return true;
      }
      case 'preview_day_close': {
        const [date] = args as any[];
        return this.previewDayClose(String(date).slice(0, 10));
      }
      case 'close_day_workers': {
        const [date, ids] = args as any[];
        const dateStr = String(date).slice(0, 10);
        const wanted = new Set((ids as any[]).map(String));
        const rows = this.previewDayClose(dateStr)
          .filter(r => wanted.has(String(r.worker_id)) && !r.month_closed);
        for (const r of rows) this.closedDays.add(`${r.worker_id}:${dateStr}`);
        log('day.closed');
        return { date: dateStr, workers: rows.length,
          absent: rows.filter(r => r.status === 'absent').length,
          paid_days: rows.reduce((a, r) => a + r.paid_days, 0),
          earned_base: Math.round(rows.reduce(
            (a, r) => a + r.earned_amount, 0) * 100) / 100,
          absence_deduction: 0,
          late_minutes: rows.reduce(
            (a, r) => a + r.late_minutes + r.early_minutes, 0),
          overtime_minutes: rows.reduce(
            (a, r) => a + r.overtime_minutes, 0) };
      }
      case 'close_day': {
        const [date] = args as any[];
        const cfg = this.data.settings[0] as any;
        const tol = Number(cfg.tolerance_minutes ?? 15);
        const mins = (t: string) => {
          const [h, m] = String(t).split(':').map(Number); return h * 60 + m;
        };
        const startM = mins(cfg.work_start ?? '08:00');
        const endM = mins(cfg.work_end ?? '16:00');
        const clock = (iso: unknown) => {
          const d = new Date(String(iso ?? ''));
          return Number.isNaN(d.getTime()) ? null : d.getHours() * 60 + d.getMinutes();
        };
        let absent = 0, late = 0, overtime = 0, paidDays = 0, earnedBase = 0;
        const workDaysMonth = (Number(cfg.work_days_per_week ?? 6) || 6) * 4 + 3;
        for (const w of this.data.worker_today) {
          // Accrual: an absent/unmarked day earns 0 and deducts 0.
          if (w.status === 'absent' || w.status == null) { absent++; continue; }
          const paid = w.status === 'present' || w.status === 'paid_leave' ? 1
            : w.status === 'half_day' ? 0.5 : 0;
          paidDays += paid;
          const payRate = w.pay_rate != null ? Number(w.pay_rate) : 0;
          const dailyRate = w.pay_type === 'monthly' ? payRate / workDaysMonth
            : w.pay_type === 'daily' ? payRate : 0;
          earnedBase += paid * dailyRate;
          if (!['present', 'half_day'].includes(w.status)) continue;
          const ci = clock(w.check_in) ?? startM;
          const co = Math.max(clock(w.check_out) ?? endM, ci);
          const overlap = Math.max(0, Math.min(co, endM) - Math.max(ci, startM));
          const missing = (endM - startM) - overlap;
          late += w.status === 'half_day' ? 0 : Math.max(0, missing - tol);
          overtime += Math.max(0, co - Math.max(ci, endM + tol));
        }
        for (const w of this.data.worker_today) this.closedDays.add(`${w.id}:${String(date).slice(0, 10)}`);
        log('day.closed');
        return { date: String(date).slice(0, 10),
          workers: this.data.worker_today.length, absent,
          paid_days: paidDays,
          earned_base: Math.round(earnedBase * 100) / 100,
          absence_deduction: 0,
          late_minutes: late, overtime_minutes: overtime };
      }
      case 'worker_month_stats': {
        const [worker, month] = args as any[];
        const monthStr = String(month).slice(0, 7);
        const w = this.data.worker_today.find(r => r.id === worker);
        if (!w) throw new Error('GM_NOT_FOUND: worker');
        const inMonth = (d: unknown) => String(d).slice(0, 7) === monthStr;
        const byDate = new Map<string, Row>();
        for (const a of this.attendanceLog)
          if (a.worker_id === worker && inMonth(a.work_date)) byDate.set(a.work_date, a);
        const attendance = [...byDate.values()]
          .sort((x, y) => String(x.work_date).localeCompare(String(y.work_date)));
        const presentDays = attendance.reduce((sum, a) =>
          sum + (a.status === 'present' ? 1 : a.status === 'half_day' ? 0.5 : 0), 0);
        const paidDays = attendance.reduce((sum, a) =>
          sum + (a.status === 'present' || a.status === 'paid_leave' ? 1
            : a.status === 'half_day' ? 0.5 : 0), 0);
        const absentDays = attendance.filter(a => a.status === 'absent').length;
        const payType = w.pay_type ?? null;
        const payRate = w.pay_rate != null ? Number(w.pay_rate) : null;
        // Payroll settings: D = n*4+3, H = end-start (no lunch), ±tolerance
        // minutes at start/end are outside deduction and bonus.
        const cfg = this.data.settings[0] as any;
        const workDaysMonth = (Number(cfg.work_days_per_week ?? 6) || 6) * 4 + 3;
        const mins = (t: string) => {
          const [h, m] = String(t).split(':').map(Number); return h * 60 + m;
        };
        const startM = mins(cfg.work_start ?? '08:00');
        const endM = mins(cfg.work_end ?? '16:00');
        const hoursPerDay = Math.max(1, (endM - startM) / 60);
        const tol = Number(cfg.tolerance_minutes ?? 15);
        const dailyRate = payRate == null ? 0
          : payType === 'monthly' ? payRate / workDaysMonth
          : payType === 'daily' ? payRate : 0;
        const hourlyRate = dailyRate / hoursPerDay;
        const overtimeCoeff = w.overtime_coeff != null
          ? Number(w.overtime_coeff) : Number(cfg.overtime_coeff ?? 1.25);
        const clock = (iso: unknown) => {
          const d = new Date(String(iso ?? ''));
          return Number.isNaN(d.getTime()) ? null : d.getHours() * 60 + d.getMinutes();
        };
        let lateMinutes = 0, earlyMinutes = 0, overtimeMinutes = 0;
        const attendanceList = attendance.map(a => {
          let late = 0, early = 0, ot = 0;
          if (a.status === 'present' || a.status === 'half_day') {
            // Worked-interval model: deduction comes from official minutes
            // NOT covered by [check_in, check_out], minus tolerance once.
            // Independent late/early/overtime from each timestamp double
            // counts when in == out (e.g. 22:06/22:06 gave 831 + 351).
            const ci = clock(a.check_in) ?? startM;
            const co = Math.max(clock(a.check_out) ?? endM, ci);
            const overlap = Math.max(0,
              Math.min(co, endM) - Math.max(ci, startM));
            const missing = (endM - startM) - overlap;
            const deduction = a.status === 'half_day'
              ? 0 : Math.max(0, missing - tol);
            const lateMissing = ci >= endM ? missing
              : Math.max(0, Math.min(ci, endM) - startM);
            late = Math.min(deduction, Math.max(0, lateMissing - tol));
            early = deduction - late;
            ot = Math.max(0, co - Math.max(ci, endM + tol));
          }
          lateMinutes += late; earlyMinutes += early; overtimeMinutes += ot;
          return { work_date: a.work_date, status: a.status,
            check_in: a.check_in, check_out: a.check_out,
            late_minutes: late, early_minutes: early, overtime_minutes: ot };
        });
        const overtimeHours = Math.round((overtimeMinutes / 60) * 100) / 100;
        const round2 = (v: number) => Math.round(v * 100) / 100;
        // Accrual model: absence earns 0 and deducts 0; only paid days earn
        // the daily rate (per-service workers earn through service fees).
        const base = round2(paidDays * dailyRate);
        const absenceDeduction = 0;
        const lateDeduction = round2(((lateMinutes + earlyMinutes) / 60)
          * hourlyRate * Number(cfg.late_coeff ?? 1.25));
        const overtimeAmount = round2((overtimeMinutes / 60)
          * hourlyRate * overtimeCoeff);
        const bonusList = this.workerBonuses
          .filter(b => b.worker_id === worker && inMonth(b.earned_on));
        const paymentList = this.workerPayments
          .filter(pay => pay.worker_id === worker && inMonth(pay.paid_on));
        const bonuses = bonusList.reduce((sum, b) => sum + Number(b.amount), 0);
        const advances = paymentList.filter(pay => pay.kind === 'advance')
          .reduce((sum, pay) => sum + Number(pay.amount), 0);
        const payments = paymentList.filter(pay => pay.kind === 'payment')
          .reduce((sum, pay) => sum + Number(pay.amount), 0);
        const serviceEarnings = monthStr === localDateStr().slice(0, 7)
          ? this.woServices.filter(sv => sv.worker_id === worker)
              .reduce((sum, sv) => sum + (Number(sv.worker_fee) || 0), 0)
          : 0;
        const taken = advances + payments;
        return {
          worker_id: worker, worker_name: w.name, phone: w.phone ?? null,
          month: `${monthStr}-01`,
          pay_type: payType, pay_rate: payRate,
          overtime_hourly: w.overtime_hourly != null
            ? Number(w.overtime_hourly) : null,
          monthly_salary: payType === 'monthly' ? payRate : null,
          present_days: presentDays, paid_days: paidDays,
          absent_days: absentDays,
          overtime_hours: overtimeHours, overtime_amount: overtimeAmount,
          base, absence_deduction: absenceDeduction, bonuses, advances,
          payments, taken, service_earnings: serviceEarnings,
          late_minutes: lateMinutes, early_minutes: earlyMinutes,
          late_deduction: lateDeduction,
          daily_rate: Math.round(dailyRate * 100) / 100,
          hourly_rate: Math.round(hourlyRate * 100) / 100,
          work_days_month: workDaysMonth, overtime_coeff: overtimeCoeff,
          remaining: Math.round((base - lateDeduction
            + overtimeAmount + bonuses + serviceEarnings - taken) * 100) / 100,
          closed: this.closedMonths.has(`${worker}:${monthStr}`),
          bonus_list: bonusList, payment_list: paymentList,
          attendance_list: attendanceList,
        };
      }
      case 'close_worker_month': {
        const [worker, month] = args as any[];
        const monthStr = String(month).slice(0, 7);
        if (monthStr > localDateStr().slice(0, 7))
          throw new Error('GM_FUTURE_MONTH: cannot close a future month');
        const key = `${worker}:${monthStr}`;
        if (this.closedMonths.has(key))
          throw new Error('GM_STATEMENT_CLOSED: month already closed for this worker');
        const stats = await this.call('worker_month_stats',
          [worker, `${monthStr}-01`]);
        const stmt = { id: uid(), worker_id: worker,
          worker_name: stats.worker_name ?? '',
          month: `${monthStr}-01`, pay_type: stats.pay_type ?? 'monthly',
          monthly_salary: stats.monthly_salary ?? null,
          paid_days: stats.paid_days ?? 0,
          base: stats.base ?? 0, base_amount: stats.base ?? 0,
          absence_deduction: 0,
          late_deduction: stats.late_deduction ?? 0,
          overtime_hours: stats.overtime_hours ?? 0,
          overtime_amount: stats.overtime_amount ?? 0,
          bonuses: stats.bonuses ?? 0,
          service_earnings: stats.service_earnings ?? 0,
          taken: stats.taken ?? 0, remaining: stats.remaining ?? 0 };
        this.closedMonths.add(key);
        this.data.worker_statements.unshift(stmt);
        log('worker.month_closed');
        return stmt;
      }
      case 'create_invoice_draft': {
        const [customer, workOrder, sale, withTva] = args as any[];
        const cust = this.data.customer_balances.find(r => r.id === customer);
        const servicesTotal = this.woServices
          .filter(r => r.work_order_id === workOrder)
          .reduce((sum, r) => sum + Number(r.quantity) * Number(r.customer_price), 0);
        const goodsTotal = this.woParts
          .filter(r => r.work_order_id === workOrder && r.install_status === 'installed')
          .reduce((sum, r) => sum + Number(r.quantity) * Number(r.unit_price), 0);
        const totalHt = Math.round((servicesTotal + goodsTotal) * 100) / 100;
        const tvaServices = withTva ? Math.round(servicesTotal * 0.09 * 100) / 100 : 0;
        const tvaGoods = withTva ? Math.round(goodsTotal * 0.19 * 100) / 100 : 0;
        const totalTtc = Math.round((totalHt + tvaServices + tvaGoods) * 100) / 100;
        const row = { id: uid(), number: null, year: new Date().getFullYear(),
          customer_id: customer, customer_name: cust?.name ?? '',
          work_order_id: workOrder ?? null, sale_id: sale ?? null,
          status: 'draft', with_tva: !!withTva, total_ht: totalHt,
          tva_services_amount: tvaServices, tva_goods_amount: tvaGoods,
          total_ttc: totalTtc, paid: 0, remaining: totalTtc, issued_at: null,
          created_at: new Date().toISOString() };
        this.data.invoice_balances.unshift(row);
        const job = this.data.jobs.find(j => j.work_order_id === workOrder);
        if (job) job.invoice_id = row.id;
        log('invoice.draft_created');
        return row.id;
      }
      case 'record_customer_payment': {
        const [customer, amount, , allocations] = args as any[];
        if (!(Number(amount) > 0)) throw new Error('GM_PAYMENT_AMOUNT: amount must be > 0');
        let allocated = 0;
        for (const a of allocations ?? []) {
          const inv = this.data.invoice_balances.find(r => r.id === a.invoice_id);
          if (!inv) throw new Error('GM_NOT_FOUND: invoice');
          inv.paid = Number(inv.paid) + Number(a.amount);
          inv.remaining = Math.round((Number(inv.total_ttc) - inv.paid) * 100) / 100;
          allocated += Number(a.amount);
          const job = this.data.jobs.find(j => j.invoice_id === inv.id);
          if (job) job.invoice_remaining = Math.max(0, inv.remaining);
        }
        if (allocated > Number(amount))
          throw new Error('GM_ALLOCATION_EXCEEDS: allocated > payment');
        const cust = this.data.customer_balances.find(r => r.id === customer);
        if (cust) cust.debt = this.data.invoice_balances
          .filter(r => r.customer_id === customer && r.status === 'approved')
          .reduce((sum, r) => sum + Math.max(0, Number(r.remaining)), 0);
        log('customer.payment_recorded'); return uid();
      }
      case 'approve_invoice': {
        const [id] = args as any[];
        const inv = this.data.invoice_balances.find(r => r.id === id);
        if (!inv) throw new Error('GM_NOT_FOUND: invoice');
        if (inv.status !== 'draft')
          throw new Error(`GM_INVOICE_LOCKED: already ${inv.status}`);
        inv.status = 'approved';
        inv.number = Math.max(0, ...this.data.invoice_balances
          .map(r => Number(r.number ?? 0))) + 1;
        inv.year = new Date().getFullYear();
        inv.issued_at = new Date().toISOString();
        const cust = this.data.customer_balances.find(r => r.id === inv.customer_id);
        if (cust) cust.debt = this.data.invoice_balances
          .filter(r => r.customer_id === inv.customer_id && r.status === 'approved')
          .reduce((sum, r) => sum + Math.max(0, Number(r.remaining)), 0);
        const job = this.data.jobs.find(j => j.invoice_id === inv.id);
        if (job) job.invoice_remaining = Math.max(0, Number(inv.remaining));
        log('invoice.approved');
        return { id: inv.id, number: inv.number, year: inv.year, total_ttc: inv.total_ttc };
      }
      case 'reopen_invoice': {
        const [id] = args as any[];
        const inv = this.data.invoice_balances.find(r => r.id === id);
        if (!inv) throw new Error('GM_NOT_FOUND: invoice');
        if (Number(inv.paid) > 0)
          throw new Error('GM_INVOICE_HAS_PAYMENTS: cannot reopen after payments');
        if (inv.status !== 'approved')
          throw new Error(`GM_INVOICE_NOT_APPROVED: already ${inv.status}`);
        inv.status = 'draft';
        inv.issued_at = null;
        const cust = this.data.customer_balances.find(r => r.id === inv.customer_id);
        if (cust) cust.debt = this.data.invoice_balances
          .filter(r => r.customer_id === inv.customer_id && r.status === 'approved')
          .reduce((sum, r) => sum + Math.max(0, Number(r.remaining)), 0);
        log('invoice.reopened');
        return { id: inv.id, status: inv.status };
      }
      case 'upsert_customer': {
        const [id, name, phone, , , type, email, photo] = args as any[];
        if (id) {
          const c = this.data.customer_balances.find(r => r.id === id);
          if (c && ['<زبون>', '<Client>'].includes(String(c.name).trim())
              && String(name).trim() !== c.name)
            throw new Error('GM_DEFAULT_CUSTOMER: default customer cannot be renamed or deleted');
          if (c) Object.assign(c, { name: String(name).trim(), phone, customer_type: type ?? c.customer_type,
            email: email ?? c.email, photo_path: photo ?? c.photo_path });
          log('customer.updated'); return id;
        }
        const row = { id: uid(), name: String(name).trim(), phone, email: email ?? null,
          customer_type: type ?? 'walk_in', photo_path: photo ?? null, debt: 0 };
        this.data.customer_balances.push(row); log('customer.created');
        return row.id;
      }
      case 'upsert_vehicle': {
        const [id, customer, make, model, plate, year, vin, , color] = args as any[];
        const cust = this.data.customer_balances.find(r => r.id === customer);
        if (id) {
          const v = this.data.vehicles.find(r => r.id === id);
          if (v && ['<سيارة>', '<Véhicule>'].includes(String(v.make).trim())
              && String(make).trim() !== v.make)
            throw new Error('GM_DEFAULT_VEHICLE: default vehicle cannot be renamed or deleted');
          if (v) Object.assign(v, { customer_id: customer, make, model, plate,
            year, vin, color: color ?? v.color });
          log('vehicle.updated'); return id;
        }
        const row = { id: uid(), customer_id: customer, customer_name: cust?.name ?? '',
          make, model, plate, year: year ?? null, vin: vin ?? null, color: color ?? null };
        this.data.vehicles.push(row); log('vehicle.created');
        return row.id;
      }
      case 'add_work_order_service': {
        const [wo, serviceId, description, quantity, price, worker, fee] = args as any[];
        const w = this.data.worker_today.find(r => r.id === worker);
        const row = { id: uid(), work_order_id: wo, service_id: serviceId ?? null, description,
          quantity: Number(quantity) || 1, customer_price: Number(price) || 0, worker_id: worker ?? null,
          worker_name: w?.name ?? null, worker_fee: fee ?? null };
        this.woServices.push(row); log('work_order.service_added');
        return row.id;
      }
      case 'add_work_order_product': {
        const [wo, product, quantity, unitPrice, confirmNegative, installStatus,
               description, unitCost] = args as any[];
        const prod = product ? this.data.stock.find(r => r.id === product) : undefined;
        const qty = Number(quantity) || 0;
        const status = installStatus ?? 'installed';
        if (!product && !String(description ?? '').trim())
          throw new Error('GM_LINE_NAME_REQUIRED: free line needs a name');
        // to_order: recorded only, no stock deduction, not invoiced yet.
        if (status === 'installed') {
          if (prod && Number(prod.balance) - qty < 0 && !confirmNegative)
            throw new Error(`GM_STOCK_NEGATIVE: ${prod.name} ${prod.balance} -> ${Number(prod.balance) - qty}`);
          if (prod) {
            prod.balance = Number(prod.balance) - qty;
            prod.is_negative = prod.balance < 0;
            prod.is_low = prod.balance <= Number(prod.min_stock ?? 0);
            prod.stock_value = prod.balance * Number(prod.unit_cost);
          }
        }
        const row = { id: uid(), work_order_id: wo, product_id: product ?? null,
          description: description ?? prod?.name ?? '',
          name: description ?? prod?.name ?? '', quantity: qty,
          unit_price: Number(unitPrice ?? prod?.sale_price ?? 0),
          unit_cost: Number(unitCost ?? prod?.unit_cost ?? 0), install_status: status };
        this.woParts.push(row); log('work_order.product_added');
        return { id: row.id, unit_cost: row.unit_cost, provisional_qty: 0 };
      }
      case 'set_part_install_status': {
        const [partId, status, confirmNegative] = args as any[];
        const part = this.woParts.find(r => r.id === partId);
        if (!part) throw new Error('GM_NOT_FOUND: part');
        if (status === 'installed' && part.install_status !== 'installed') {
          const prod = this.data.stock.find(r => r.id === part.product_id);
          const qty = Number(part.quantity);
          if (prod && Number(prod.balance) - qty < 0 && !confirmNegative)
            throw new Error(`GM_STOCK_NEGATIVE: ${prod.name} ${prod.balance} -> ${Number(prod.balance) - qty}`);
          if (prod) {
            prod.balance = Number(prod.balance) - qty;
            prod.is_negative = prod.balance < 0;
            prod.stock_value = prod.balance * Number(prod.unit_cost);
          }
        }
        part.install_status = status; log('work_order.part_status');
        return null;
      }
      case 'job_card': {
        let job = this.data.jobs.find(j => j.id === args[0]
          || j.work_order_id === args[0] || j.appointment_id === args[0]);
        if (!job) {
          // Work order/appointment without a job row: open a card for it
          // anyway (the card must never be unavailable).
          const woRow = [...this.data.current_repairs,
                         ...this.data.repairs_delivered_today]
            .find(r => r.id === args[0]);
          const apptRow = this.data.scheduled_repairs.find(r => r.id === args[0]);
          const base = woRow ?? apptRow;
          if (!base) throw new Error('GM_NOT_FOUND: job');
          job = this.newJob(base.customer_id, base.vehicle_id, base.status);
          job.number = base.number ?? job.number;
          job.year = base.year ?? job.year;
          if (woRow) {
            job.work_order_id = woRow.id;
            woRow.job_id = job.id;
            job.invoice_id = this.data.invoice_balances
              .find(r => r.work_order_id === woRow.id)?.id ?? null;
          }
          if (apptRow) {
            job.appointment_id = apptRow.id;
            apptRow.job_id = job.id;
          }
        }
        const cust = this.data.customer_balances.find(r => r.id === job.customer_id);
        const veh = this.data.vehicles.find(r => r.id === job.vehicle_id);
        const appt = this.data.scheduled_repairs.find(r => r.id === job.appointment_id);
        const wo = [...this.data.current_repairs, ...this.data.repairs_delivered_today]
          .find(r => r.id === job.work_order_id);
        const invRow = this.data.invoice_balances.find(r => r.id === job.invoice_id);
        const inv = invRow ? { ...invRow, items: [
          ...this.woServices.filter(r => r.work_order_id === job.work_order_id)
            .map(r => ({ id: r.id, kind: 'service', description: r.description,
              quantity: r.quantity, unit_price_ht: r.customer_price,
              line_ht: Number(r.quantity) * Number(r.customer_price) })),
          ...this.woParts.filter(r => r.work_order_id === job.work_order_id
              && r.install_status === 'installed')
            .map(r => ({ id: r.id, kind: 'goods', description: r.description ?? r.name,
              quantity: r.quantity, unit_price_ht: r.unit_price,
              line_ht: Number(r.quantity) * Number(r.unit_price) })),
        ] } : undefined;
        const parts = this.woParts.filter(r => r.work_order_id === job.work_order_id);
        return structuredClone({
          job, customer: cust ?? null, vehicle: veh ?? null,
          appointment: appt ?? null, work_order: wo ?? null,
          services: this.woServices.filter(r => r.work_order_id === job.work_order_id),
          parts,
          waiting_parts: parts.filter(r => r.install_status !== 'installed'),
          invoice: inv ?? null,
          photos: this.data.attachments.filter(a =>
            (a.owner_type === 'job' && a.owner_id === job.id) ||
            (a.owner_type === 'work_order' && a.owner_id === job.work_order_id) ||
            (a.owner_type === 'appointment' && a.owner_id === job.appointment_id)),
        });
      }
      case 'upsert_product': {
        const [id, name, sku, purchasePrice, salePrice, minStock] = args as any[];
        if (id) {
          const prod = this.data.stock.find(r => r.id === id);
          if (prod) Object.assign(prod, { name, sku, unit_cost: Number(purchasePrice),
            sale_price: Number(salePrice), min_stock: Number(minStock ?? 0) });
          log('product.updated'); return id;
        }
        const row = { id: uid(), name, sku: sku ?? null, sale_price: Number(salePrice) || 0,
          unit_cost: Number(purchasePrice) || 0, balance: 0,
          min_stock: Number(minStock ?? 0), stock_value: 0, is_negative: false, is_low: true };
        this.data.stock.push(row); log('product.created');
        return row.id;
      }
      case 'upsert_service': {
        const [id, nameAr, nameFr, defaultPrice] = args as any[];
        if (id) {
          const svc = this.data.services.find(r => r.id === id);
          if (svc) Object.assign(svc, { name_ar: nameAr, name_fr: nameFr,
            default_price: Number(defaultPrice) || 0 });
          log('service.updated'); return id;
        }
        const row = { id: uid(), name_ar: nameAr, name_fr: nameFr ?? null,
          default_price: Number(defaultPrice) || 0 };
        this.data.services.push(row); log('service.created');
        return row.id;
      }
      case 'upsert_supplier': {
        const [id, name, phone] = args as any[];
        if (id) {
          const sup = this.data.suppliers.find(r => r.id === id);
          if (sup) Object.assign(sup, { name, phone });
          log('supplier.updated'); return id;
        }
        const row = { id: uid(), name, phone: phone ?? null };
        this.data.suppliers.push(row); log('supplier.created');
        return row.id;
      }
      case 'update_work_order_product': {
        const [lineId, description, quantity, unitPrice, unitCost, installStatus,
               confirmNegative] = args as any[];
        const part = this.woParts.find(r => r.id === lineId);
        if (!part) throw new Error('GM_NOT_FOUND: part line');
        const status = installStatus ?? part.install_status;
        if (part.install_status === 'installed' && status !== 'installed')
          throw new Error('GM_PART_STATE: installed part cannot go back');
        const qty = Number(quantity) || 0;
        const prod = part.product_id
          ? this.data.stock.find(r => r.id === part.product_id) : undefined;
        // Stock delta: newly installed deducts qty; installed qty change adjusts.
        let delta = 0;
        if (prod && status === 'installed' && part.install_status !== 'installed') delta = qty;
        else if (prod && status === 'installed') delta = qty - Number(part.quantity);
        if (prod && delta > 0 && Number(prod.balance) - delta < 0 && !confirmNegative)
          throw new Error(`GM_STOCK_NEGATIVE: ${prod.name} ${prod.balance} -> ${Number(prod.balance) - delta}`);
        if (prod && delta !== 0) {
          prod.balance = Number(prod.balance) - delta;
          prod.is_negative = prod.balance < 0;
          prod.stock_value = prod.balance * Number(prod.unit_cost);
        }
        Object.assign(part, { description, name: description, quantity: qty,
          unit_price: Number(unitPrice) || 0,
          unit_cost: unitCost != null ? Number(unitCost) : part.unit_cost,
          install_status: status });
        log('work_order.product_updated');
        return { id: part.id, install_status: status };
      }
      case 'update_work_order_service': {
        const [lineId, description, quantity, price, worker, fee] = args as any[];
        const svc = this.woServices.find(r => r.id === lineId);
        if (!svc) throw new Error('GM_NOT_FOUND: service line');
        const w = this.data.worker_today.find(r => r.id === worker);
        Object.assign(svc, { description, quantity: Number(quantity) || 1,
          customer_price: Number(price) || 0, worker_id: worker ?? null,
          worker_name: w?.name ?? null, worker_fee: fee ?? null });
        log('work_order.service_updated');
        return { id: svc.id };
      }
      case 'delete_work_order_line': {
        const [kind, lineId] = args as any[];
        if (kind === 'product') {
          const part = this.woParts.find(r => r.id === lineId);
          if (!part) throw new Error('GM_NOT_FOUND: part line');
          if (part.install_status === 'installed' && part.product_id) {
            const prod = this.data.stock.find(r => r.id === part.product_id);
            if (prod) {
              prod.balance = Number(prod.balance) + Number(part.quantity);
              prod.is_negative = prod.balance < 0;
              prod.stock_value = prod.balance * Number(prod.unit_cost);
            }
          }
          this.woParts = this.woParts.filter(r => r.id !== lineId);
        } else {
          this.woServices = this.woServices.filter(r => r.id !== lineId);
        }
        log('work_order.line_deleted');
        return { deleted: lineId };
      }
      case 'dashboard_alerts': {
        const limit = Math.min(20, Math.max(1, Number(args[0]) || 5));
        const now = new Date();
        const horizon = new Date(now); horizon.setDate(horizon.getDate() + 8);
        horizon.setHours(0, 0, 0, 0);
        const appts = this.data.scheduled_repairs
          .filter(r => ['booked', 'arrived'].includes(r.status)
            && new Date(r.starts_at) < horizon)
          .sort((a, b) => String(a.starts_at).localeCompare(String(b.starts_at)));
        const low = this.data.stock.filter(r => r.is_low)
          .sort((a, b) => Number(a.balance) - Number(b.balance));
        const oldCutoff = Date.now() - 30 * 86400000;
        const debts = this.data.invoice_balances
          .filter(r => r.status === 'approved' && Number(r.remaining) > 0
            && r.issued_at && new Date(r.issued_at).getTime() < oldCutoff)
          .sort((a, b) => String(a.issued_at).localeCompare(String(b.issued_at)));
        return structuredClone({
          appointments: {
            total: appts.length,
            overdue: appts.filter(r => new Date(r.starts_at) < now).length,
            today: appts.filter(r =>
              localDateStr(new Date(r.starts_at)) === localDateStr()).length,
            rows: appts.slice(0, limit),
          },
          low_stock: {
            total: low.length,
            negative: low.filter(r => r.is_negative).length,
            rows: low.slice(0, limit),
          },
          old_debts: {
            total: debts.length,
            total_remaining: debts.reduce(
              (sum, r) => sum + Number(r.remaining), 0),
            rows: debts.slice(0, limit).map(r => ({ ...r,
              age_days: Math.floor(
                (Date.now() - new Date(r.issued_at).getTime()) / 86400000) })),
          },
        });
      }
      case 'audit_trail_page': {
        const [page, pageSize, search] = args as any[];
        const q = String(search ?? '').trim().toLowerCase();
        const all = [...this.data.audit_trail]
          .sort((a, b) => Number(b.seq ?? 0) - Number(a.seq ?? 0))
          .filter(r => !q || JSON.stringify(r).toLowerCase().includes(q));
        const p = Math.max(1, Number(page) || 1), ps = Math.max(1, Number(pageSize) || 25);
        return { rows: structuredClone(all.slice((p - 1) * ps, p * ps)), total: all.length };
      }
      case 'attachments_page': {
        const [page, pageSize, search] = args as any[];
        const q = String(search ?? '').trim().toLowerCase();
        const all = [...this.data.attachments]
          .sort((a, b) => String(b.created_at).localeCompare(String(a.created_at)))
          .filter(r => !q || JSON.stringify(r).toLowerCase().includes(q));
        const p = Math.max(1, Number(page) || 1), ps = Math.max(1, Number(pageSize) || 25);
        return { rows: structuredClone(all.slice((p - 1) * ps, p * ps)), total: all.length };
      }
      case 'owner_search': {
        const q = String(args[0] ?? '').trim().toLowerCase();
        const limit = Math.max(1, Number(args[1]) || 20);
        const hit = (...vals: unknown[]) => !q || vals.some(v => String(v ?? '').toLowerCase().includes(q));
        return [
          ...this.data.customer_balances.filter(r => hit(r.name, r.phone))
            .map(r => ({ kind: 'customer', id: r.id, label: r.name })),
          ...this.data.vehicles.filter(r => hit(r.plate, r.make, r.model, r.customer_name))
            .map(r => ({ kind: 'vehicle', id: r.id, label: `${r.make} ${r.model} — ${r.plate}` })),
          ...this.data.jobs.filter(r => hit(r.number, r.plate, r.customer_name, r.make, r.model))
            .map(r => ({ kind: 'job', id: r.id, label: `${r.year}/${r.number} — ${r.customer_name} — ${r.plate}` })),
        ].slice(0, limit);
      }
      case 'reopen_day': {
        const [date, adminPassword] = args as any[];
        const dateStr = String(date).slice(0, 10);
        let stored: string | null = null;
        try { stored = localStorage.getItem('gm-admin-hash'); } catch { /* ignore */ }
        let ok = false;
        if (stored) {
          const [salt, hash] = stored.split(':');
          ok = (await sha256Hex(`${salt}:${String(adminPassword ?? '')}`)) === hash;
        }
        if (!ok) throw new Error('GM_ADMIN_PASSWORD: wrong admin password');
        if ([...this.closedMonths].some(k => k.endsWith(`:${dateStr.slice(0, 7)}`)))
          throw new Error('GM_MONTH_CLOSED: month already closed');
        const keys = [...this.closedDays].filter(k => k.endsWith(`:${dateStr}`));
        if (keys.length === 0)
          throw new Error('GM_DAY_NOT_CLOSED: day is not closed');
        for (const k of keys) this.closedDays.delete(k);
        this.data.audit_trail.unshift({ id: uid(),
          seq: (this.data.audit_trail[0]?.seq ?? 0) + 1, event_type: 'day.reopened',
          entity_type: 'day', entity_id: dateStr, payload: { date: dateStr, workers: keys.length },
          created_at: new Date().toISOString() });
        return { date: dateStr, workers: keys.length };
      }
      case 'update_product': {
        const [id, name, reference, purchasePrice, salePrice, stockDelta, reason] = args as any[];
        const prod = this.data.stock.find(r => r.id === id);
        if (!prod) throw new Error('GM_NOT_FOUND: product');
        const cost = Number(purchasePrice) || 0, sale = Number(salePrice) || 0;
        if (cost > 0 && !(sale > cost))
          throw new Error('GM_PRICE_ORDER: sale price must be greater than purchase price');
        const delta = Number(stockDelta) || 0;
        Object.assign(prod, { name: String(name).trim(), sku: reference ?? null,
          unit_cost: cost, sale_price: sale, balance: Number(prod.balance) + delta });
        prod.is_negative = prod.balance < 0;
        prod.is_low = prod.balance <= Number(prod.min_stock ?? 0);
        prod.stock_value = prod.balance * cost;
        this.data.audit_trail.unshift({ id: uid(),
          seq: (this.data.audit_trail[0]?.seq ?? 0) + 1, event_type: 'product.updated',
          entity_type: 'product', entity_id: id,
          payload: { name: prod.name, delta, balance: prod.balance, reason: reason ?? null },
          created_at: new Date().toISOString() });
        return { id, stock: prod.balance };
      }
      case 'seed_big_dataset': {
        const [scale, confirm] = args as any[];
        if (!confirm) throw new Error('GM_SEED_CONFIRM: confirmation required');
        const k = Math.max(0.1, Math.min(2, Number(scale) || 1));
        const run = `seed-${Date.now().toString(36)}`;
        const nCust = Math.round(300 * k), nProd = Math.round(200 * k),
          nJobs = Math.round(250 * k), nAtt = Math.round(100 * k);
        for (let i = 0; i < nCust; i++) {
          const cid = `${run}-c${i}`, vid = `${run}-v${i}`;
          this.data.customer_balances.push({ id: cid, name: `زبون اختبار ${i + 1}`,
            phone: `05${String(50000000 + i)}`, email: null,
            customer_type: i % 3 ? 'regular' : 'walk_in', photo_path: null, debt: 0 });
          this.data.vehicles.push({ id: vid, customer_id: cid,
            customer_name: `زبون اختبار ${i + 1}`, make: 'Renault', model: 'Symbol',
            plate: `${10000 + i}-116-16`, year: 2015 + (i % 10), vin: null, color: null });
        }
        for (let i = 0; i < nProd; i++)
          this.data.stock.push({ id: `${run}-p${i}`, name: `قطعة اختبار ${i + 1}`,
            sku: `SEED-${i + 1}`, sale_price: 1000 + i, unit_cost: 600 + i,
            balance: i % 20, min_stock: 2, stock_value: (i % 20) * (600 + i),
            is_negative: false, is_low: (i % 20) <= 2 });
        for (let i = 0; i < nJobs; i++) {
          const cid = `${run}-c${i % nCust}`, vid = `${run}-v${i % nCust}`;
          this.data.jobs.push({ id: `${run}-job${i}`, number: 1000 + i, year: 2026,
            status: 'in_repair', customer_id: cid,
            customer_name: `زبون اختبار ${(i % nCust) + 1}`, customer_type: 'regular',
            vehicle_id: vid, make: 'Renault', model: 'Symbol',
            plate: `${10000 + (i % nCust)}-116-16`, appointment_id: null,
            work_order_id: `${run}-wo${i}`, invoice_id: null, appointments_count: 0,
            work_orders_count: 1, parts_waiting_count: 0, invoice_remaining: 0,
            photos_count: 0, created_at: new Date().toISOString() });
          this.data.current_repairs.push({ id: `${run}-wo${i}`, job_id: `${run}-job${i}`,
            customer_id: cid, vehicle_id: vid, number: 1000 + i, year: 2026,
            status: 'in_repair', priority: 'normal',
            customer_name: `زبون اختبار ${(i % nCust) + 1}`, make: 'Renault',
            model: 'Symbol', plate: `${10000 + (i % nCust)}-116-16`,
            workers: '', total_ht: 5000 + i });
        }
        for (let i = 0; i < nAtt; i++)
          this.data.attachments.push({ id: `${run}-att${i}`, owner_type: 'job',
            owner_id: `${run}-job${i % nJobs}`,
            owner_label: `2026/${1000 + (i % nJobs)}`,
            file_path: `photos/seed-${i}.jpg`, mime_type: 'image/jpeg',
            size_bytes: 100000 + i, sha256: 'd'.repeat(64),
            description: 'مرفق اختبار', created_at: new Date().toISOString() });
        const counts = { customers: nCust, vehicles: nCust, products: nProd,
          jobs: nJobs, repairs: nJobs, attachments: nAtt };
        this.data.audit_trail.unshift({ id: uid(),
          seq: (this.data.audit_trail[0]?.seq ?? 0) + 1, event_type: 'seed.created',
          entity_type: 'seed', entity_id: run, payload: counts,
          created_at: new Date().toISOString() });
        return counts;
      }
      case 'wipe_seed_data': {
        const [confirm] = args as any[];
        if (!confirm) throw new Error('GM_SEED_CONFIRM: confirmation required');
        const counts: Record<string, number> = {};
        const wipe = (key: string, label: string) => {
          const before = this.data[key].length;
          this.data[key] = this.data[key].filter(r => !String(r.id).startsWith('seed-'));
          counts[label] = before - this.data[key].length;
        };
        wipe('customer_balances', 'customers'); wipe('vehicles', 'vehicles');
        wipe('stock', 'products'); wipe('jobs', 'jobs');
        wipe('current_repairs', 'repairs'); wipe('attachments', 'attachments');
        this.data.audit_trail.unshift({ id: uid(),
          seq: (this.data.audit_trail[0]?.seq ?? 0) + 1, event_type: 'seed.wiped',
          entity_type: 'seed', entity_id: 'seed', payload: counts,
          created_at: new Date().toISOString() });
        return counts;
      }
      case 'verify_all': return [];
      default: throw new Error(`GM_UNKNOWN_FUNCTION: ${fn}`);
    }
  }
  async backup() { return 'demo-backup (browser preview only)'; }
  async printPdf() { window.print(); }
  async savePdf() { window.print(); return null; } // demo: honest print fallback
  async openAttachment() { /* demo: no OS file; UI shows an info toast */ }
  async savePhoto(name: string, data: ArrayBuffer) {
    const path = `demo-photos/${uid()}-${name}`;
    const ext = name.toLowerCase().split('.').pop() ?? '';
    const type = ({ png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg',
      gif: 'image/gif', webp: 'image/webp', svg: 'image/svg+xml',
      pdf: 'application/pdf' } as Record<string, string>)[ext]
      ?? 'application/octet-stream';
    this.photoStore.set(path, URL.createObjectURL(new Blob([data], { type })));
    return path;
  }
  async readPhoto(path: string) {
    if (/^(data:|blob:|https?:)/.test(path)) return path;
    return this.photoStore.get(path) ?? null;
  }
}

/* If the database is not connected the interface must still open: any
   Electron call that fails with GM_DB_OFFLINE (or any connection error)
   switches this client to demo data and notifies the UI to show a banner. */
class FallbackClient implements GarageClient {
  mode: 'electron' | 'demo' = 'electron';
  private electron = new ElectronClient();
  private demo = new DemoClient();
  private offline = false;
  private async run<T>(op: (c: GarageClient) => Promise<T>): Promise<T> {
    if (this.offline) return op(this.demo);
    try {
      return await op(this.electron);
    } catch (e: any) {
      const msg = String(e?.message ?? e);
      if (/GM_DB_OFFLINE|ECONNREFUSED|connection|terminating connection/i.test(msg)) {
        this.offline = true;
        this.mode = 'demo';
        window.dispatchEvent(new CustomEvent('garage-db-offline', { detail: msg }));
        return op(this.demo);
      }
      throw e; // business errors (GM_STOCK_NEGATIVE…) still reach the UI
    }
  }
  view(name: string) { return this.run(c => c.view(name)); }
  call(fn: string, args: unknown[] = []) { return this.run(c => c.call(fn, args)); }
  backup() { return this.run(c => c.backup()); }
  printPdf(title: string) { return this.electron.printPdf(title); }
  savePdf(title: string) {
    return window.garage?.savePdf ? this.electron.savePdf(title) : this.demo.savePdf();
  }
  openAttachment(path: string) {
    return window.garage?.openAttachment
      ? this.electron.openAttachment(path) : this.demo.openAttachment();
  }
  // Photos live on disk, not in the database: use Electron storage even
  // when the database fell back to demo data.
  savePhoto(name: string, data: ArrayBuffer) {
    return window.garage?.savePhoto
      ? this.electron.savePhoto(name, data) : this.demo.savePhoto(name, data);
  }
  readPhoto(path: string) {
    return window.garage?.readPhoto
      ? this.electron.readPhoto(path) : this.demo.readPhoto(path);
  }
}

installTauriBridge();
export const client: GarageClient =
  typeof window !== 'undefined' && window.garage ? new FallbackClient() : new DemoClient();
