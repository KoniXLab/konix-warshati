import { useEffect, useMemo, useState, type ReactNode } from 'react';
import { EmptyState } from './primitives';
import { T } from '../i18n';

export interface Column<T> {
  key: string; header: string; numeric?: boolean; className?: string;
  /** Set false to disable header sorting for this column. */
  sortable?: boolean;
  /** Value used for sorting; defaults to row[key]. */
  sortValue?: (row: T) => string | number | null | undefined;
  render: (row: T) => ReactNode;
}

function compareValues(a: unknown, b: unknown): number {
  if (a == null && b == null) return 0;
  if (a == null) return 1;
  if (b == null) return -1;
  const na = Number(a), nb = Number(b);
  if (String(a).trim() !== '' && String(b).trim() !== '' &&
      Number.isFinite(na) && Number.isFinite(nb)) return na - nb;
  return String(a).localeCompare(String(b), ['ar', 'fr'], { numeric: true, sensitivity: 'base' });
}

/** The one stable table component for every screen: optional search with
    result count, header sorting (numeric-aware, Arabic locale), pagination
    with page-size selector, selectable rows (controlled or internal),
    money-tint columns, empty/loading states, fit to parent. */
export function DataTable<T extends { id?: string }>({ columns, rows, emptyText, onRowClick,
  onRowDoubleClick, searchable, paginable, pageSize: initialPageSize = 10, selectable,
  selectedId, onSelect, loading, footer, fill,
  total, page: serverPage, onPageChange, onSearchChange, onPageSizeChange }: {
  columns: Column<T>[]; rows: T[]; emptyText: string;
  onRowClick?: (row: T) => void;
  onRowDoubleClick?: (row: T) => void;
  /** Server pagination: rows is already one page; total/page/onPageChange
      drive the pager and search is reported (debounced) instead of
      filtering locally. Client-side mode is unchanged when absent. */
  total?: number; page?: number; onPageChange?: (page: number) => void;
  onSearchChange?: (search: string) => void;
  onPageSizeChange?: (pageSize: number) => void;
  searchable?: boolean;
  paginable?: boolean; pageSize?: number;
  selectable?: boolean; selectedId?: string | null;
  onSelect?: (row: T) => void;
  loading?: boolean;
  footer?: ReactNode;
  /** Fill the page content height (rows scroll inside, pager pinned
      at the bottom). Defaults to true for paginable main tables;
      small popup tables keep natural height. */
  fill?: boolean;
}) {
  const fillHeight = fill ?? !!paginable;
  const [query, setQuery] = useState('');
  const serverMode = total !== undefined && onPageChange !== undefined;
  const [innerPage, setInnerPage] = useState(1);
  const page = serverMode ? (serverPage ?? 1) : innerPage;
  const setPage = (n: number) => { if (serverMode) onPageChange!(n); else setInnerPage(n); };
  const [pageSize, setPageSize] = useState(initialPageSize);
  const [sort, setSort] = useState<{ key: string; dir: 1 | -1 } | null>(null);
  const [innerSelected, setInnerSelected] = useState<string | null>(null);
  const effectiveSelected = selectedId !== undefined ? selectedId : innerSelected;
  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();
    const base = (serverMode || !searchable || !q) ? rows
      : rows.filter(r => JSON.stringify(r).toLowerCase().includes(q));
    if (serverMode || !sort) return base;
    const col = columns.find(c => c.key === sort.key);
    if (!col) return base;
    const val = (r: T) => col.sortValue ? col.sortValue(r)
      : (r as Record<string, unknown>)[col.key];
    return [...base].sort((a, b) => sort.dir * compareValues(val(a), val(b)));
  }, [rows, query, searchable, sort, columns, serverMode]);
  // Debounced server search (300ms); typing never filters the page locally.
  useEffect(() => {
    if (!onSearchChange) return;
    const t = setTimeout(() => onSearchChange(query.trim()), 300);
    return () => clearTimeout(t);
  }, [query, onSearchChange]);
  const resultCount = serverMode ? (total ?? 0) : filtered.length;
  const pages = paginable ? Math.max(1, Math.ceil(resultCount / pageSize)) : 1;
  useEffect(() => { if (!serverMode) setInnerPage(1); }, [query, rows, pageSize, serverMode]);
  useEffect(() => { if (!serverMode && innerPage > pages) setInnerPage(pages); }, [innerPage, pages, serverMode]);
  const shown = serverMode ? filtered
    : paginable ? filtered.slice((page - 1) * pageSize, page * pageSize) : filtered;
  const pick = (row: T) => {
    if (selectable) { if (row.id != null) setInnerSelected(row.id); onSelect?.(row); }
    onRowClick?.(row);
  };
  const toggleSort = (c: Column<T>) => {
    if (serverMode || c.sortable === false) return;
    setSort(prev => prev?.key === c.key
      ? (prev.dir === 1 ? { key: c.key, dir: -1 } : null)
      : { key: c.key, dir: 1 });
  };
  const selectedIndex = selectable && effectiveSelected != null
    ? filtered.findIndex(r => r.id === effectiveSelected) : -1;
  return (
    <div className={`gm-table-wrap${fillHeight ? ' is-fill' : ''}`}>
      {searchable && (
        <div className="gm-table-tools">
          <input className="gm-input gm-table-search" type="search" value={query}
            placeholder={T('ابحث في الجدول…')} aria-label={T('ابحث في الجدول…')}
            onChange={e => setQuery(e.target.value)} />
          <span className="gm-table-count">{T('{0} نتيجة', resultCount)}</span>
        </div>
      )}
      <div className="gm-table-scroll">
      {loading ? <EmptyState text={T('جار التحميل…')} />
      : shown.length === 0 ? <EmptyState text={emptyText} /> : (
      <table className="gm-table">
        <thead><tr>
          {columns.map(c => {
            const active = sort?.key === c.key;
            const canSort = !serverMode && c.sortable !== false;
            return (
            <th key={c.key} aria-sort={active ? (sort.dir === 1 ? 'ascending' : 'descending') : undefined}
              className={[c.numeric ? 'is-num' : '', c.className ?? '',
                canSort ? 'is-sortable' : '', active ? 'is-sorted' : ''].join(' ').trim()}
              onClick={canSort ? () => toggleSort(c) : undefined}>
              {c.header}
              {canSort && <span className="gm-table-sort" aria-hidden="true">
                {active ? (sort.dir === 1 ? ' ↑' : ' ↓') : ' ↕'}</span>}
            </th>); })}
        </tr></thead>
        <tbody>
          {shown.map((row, i) => {
            const selected = selectable && row.id != null && row.id === effectiveSelected;
            return (
            <tr key={row.id ?? i}
              onClick={(selectable || onRowClick) ? () => pick(row) : undefined}
              onDoubleClick={onRowDoubleClick ? () => onRowDoubleClick(row) : undefined}
              onKeyDown={selectable ? e => {
                if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); pick(row); }
              } : undefined}
              tabIndex={selectable ? 0 : undefined}
              aria-selected={selectable ? !!selected : undefined}
              className={[onRowClick || onRowDoubleClick || selectable ? 'is-clickable' : '',
                selected ? 'is-selected' : ''].join(' ').trim()}>
              {columns.map(c => (
                <td key={c.key} className={[c.numeric ? 'is-num' : '', c.className ?? ''].join(' ').trim()}>
                  {c.numeric ? <bdi dir="ltr">{c.render(row)}</bdi> : c.render(row)}
                </td>
              ))}
            </tr>
            );
          })}
        </tbody>
        {footer && <tfoot>{footer}</tfoot>}
      </table>
      )}
      </div>
      {(paginable || selectable) && resultCount > 0 && (
        <div className="gm-table-pager">
          <div className="gm-table-pager__zone gm-table-pager__zone--start">
            <span className="gm-table-count">{T('{0} نتيجة', resultCount)}</span>
            {selectable && <span className="gm-table-count gm-table-selection">
              {T('التحديد: {0} / {1}', selectedIndex >= 0 ? selectedIndex + 1 : 0, resultCount)}
            </span>}
          </div>
          <div className="gm-table-pager__zone gm-table-pager__zone--center">
            {paginable && <>
            <button type="button" className="gm-table-pager__btn" disabled={page <= 1}
              onClick={() => setPage(page - 1)}>{T('السابق')}</button>
            {Array.from({ length: pages }, (_, i) => i + 1)
              .filter(n => n === 1 || n === pages || Math.abs(n - page) <= 1)
              .map((n, i, arr) => (
                <span key={n} className="gm-table-pager__item">
                  {i > 0 && arr[i - 1] < n - 1 && <span className="gm-table-pager__gap">…</span>}
                  <button type="button" aria-current={n === page ? 'page' : undefined}
                    className={`gm-table-pager__btn${n === page ? ' is-current' : ''}`}
                    onClick={() => setPage(n)}>{n}</button>
                </span>
              ))}
            <button type="button" className="gm-table-pager__btn" disabled={page >= pages}
              onClick={() => setPage(page + 1)}>{T('التالي')}</button>
            </>}
          </div>
          <div className="gm-table-pager__zone gm-table-pager__zone--end">
            {paginable && <>
            <span className="gm-table-count">{T('صفحة {0} من {1}', page, pages)}</span>
            <select className="gm-input gm-table-pagesize" value={pageSize}
              aria-label={T('عدد الصفوف في الصفحة')}
              onChange={e => { setPageSize(Number(e.target.value)); onPageSizeChange?.(Number(e.target.value)); }}>
              {[10, 15, 25, 50].map(n =>
                <option key={n} value={n}>{T('{0} / صفحة', n)}</option>)}
            </select>
            </>}
          </div>
        </div>
      )}
    </div>
  );
}

/** Week strip for appointments; today highlighted. */
export function WeekStrip({ days }: {
  days: { label: string; day: number; note?: string; today?: boolean }[];
}) {
  return (
    <div className="gm-week">
      {days.map((d, i) => (
        <div key={i} className={`gm-week__day${d.today ? ' is-today' : ''}`}>
          {d.label}
          <b>{d.day}</b>
          {d.note && <span className="gm-week__note">{d.note}</span>}
        </div>
      ))}
    </div>
  );
}
