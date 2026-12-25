import { useEffect, useRef, useState } from 'react';
import { client } from '../data/client';

/* Stored photos are relative paths (Electron userData); resolve them to a
   data URL through IPC before display. data:/blob:/http: pass through. */
/* LRU cache capped at 60 entries: attachments page must not grow RAM
   without bound; oldest entries are evicted (re-read on demand). */
const CACHE_MAX = 60;
const cache = new Map<string, string | null>();
function cacheGet(path: string): string | null | undefined {
  if (!cache.has(path)) return undefined;
  const v = cache.get(path) ?? null;
  cache.delete(path); cache.set(path, v); // refresh recency
  return v;
}
function cacheSet(path: string, v: string | null) {
  cache.delete(path); cache.set(path, v);
  while (cache.size > CACHE_MAX) cache.delete(cache.keys().next().value as string);
}

export function usePhotoSrc(path?: string | null): string | undefined {
  const direct = path && /^(data:|blob:|https?:)/.test(path) ? path : undefined;
  const [resolved, setResolved] = useState<string | undefined>(
    () => direct ?? (path ? cacheGet(path) ?? undefined : undefined));
  useEffect(() => {
    if (!path || direct) { setResolved(direct); return; }
    const hit = cacheGet(path);
    if (hit !== undefined) { setResolved(hit ?? undefined); return; }
    let alive = true;
    client.readPhoto(path)
      .then(src => { cacheSet(path, src); if (alive) setResolved(src ?? undefined); })
      .catch(() => { cacheSet(path, null); if (alive) setResolved(undefined); });
    return () => { alive = false; };
  }, [path, direct]);
  return direct ?? resolved;
}

/** <img> for a stored photo path; renders nothing until resolved. */
export function ResolvedPhoto({ path, alt, title, className }: {
  path?: string | null; alt?: string; title?: string; className?: string;
}) {
  const src = usePhotoSrc(path);
  if (!src) return null;
  return <img src={src} alt={alt ?? ''} title={title} className={className} loading="lazy" />;
}

export interface GridPhoto { id: string; path?: string | null; caption?: string | null; }

/** The one photo grid: vehicle photos, job-card photos, attachments.
    Optional per-photo delete; empty state via emptyText. */
export function PhotoGrid({ photos, onDelete, deleteLabel, emptyText, highlightId }: {
  photos: GridPhoto[];
  onDelete?: (id: string) => void;
  deleteLabel?: string;
  emptyText?: string;
  /** Ring + scroll into view (double-clicked attachment in owner gallery). */
  highlightId?: string | null;
}) {
  const hlRef = useRef<HTMLSpanElement>(null);
  useEffect(() => {
    hlRef.current?.scrollIntoView({ block: 'center', behavior: 'smooth' });
  }, [highlightId, photos.length]);
  if (photos.length === 0)
    return emptyText ? <div className="gm-muted">{emptyText}</div> : null;
  return (
    <div className="gm-gallery">
      {photos.map(p => (
        <span key={p.id} ref={p.id === highlightId ? hlRef : undefined}
          className={`gm-thumb-wrap${p.id === highlightId ? ' is-highlight' : ''}`}>
          <ResolvedPhoto path={p.path} alt={p.caption ?? ''} title={p.caption ?? undefined}
            className="gm-thumb" />
          {onDelete && (
            <button type="button" className="rm" aria-label={deleteLabel ?? '×'}
              onClick={() => onDelete(p.id)}>×</button>
          )}
        </span>
      ))}
    </div>
  );
}
