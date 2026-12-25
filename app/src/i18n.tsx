import {
  createContext, useCallback, useContext, useEffect, useMemo, useState, type ReactNode,
} from 'react';
import { FR } from './i18n.fr';

export type Lang = 'ar' | 'fr';
export type Dir = 'rtl' | 'ltr';

const STORAGE_KEY = 'gm-lang';
const ARABIC = /[\u0600-\u06FF]/;

let currentLang: Lang = 'ar';
let currentDir: Dir = 'rtl';
const warned = new Set<string>();

/** Translate an Arabic source string to the active UI language.
    Optional params fill `{0}`, `{1}`… placeholders in either language. */
export function T(text: string, ...params: (string | number)[]): string {
  let out = text;
  if (currentLang === 'fr') {
    const hit = FR[text];
    if (hit !== undefined) out = hit;
    else if (ARABIC.test(text) && !warned.has(text)) {
      warned.add(text);
      console.warn('[i18n] missing FR translation:', text);
    }
  }
  if (params.length) {
    out = out.replace(/\{(\d+)\}/g, (_, i) => String(params[Number(i)] ?? ''));
  }
  return out;
}

export const getLang = (): Lang => currentLang;
export const getDir = (): Dir => currentDir;
export const isFr = (): boolean => currentLang === 'fr';

function readStored(): Lang {
  try {
    return localStorage.getItem(STORAGE_KEY) === 'fr' ? 'fr' : 'ar';
  } catch {
    return 'ar';
  }
}

function applyDocument(lang: Lang) {
  if (typeof document === 'undefined') return;
  const dir: Dir = lang === 'ar' ? 'rtl' : 'ltr';
  currentLang = lang;
  currentDir = dir;
  document.documentElement.lang = lang === 'ar' ? 'ar' : 'fr';
  document.documentElement.dir = dir;
  document.title = lang === 'ar'
    ? 'KoniX Warshati — كونيكس ورشتي'
    : "KoniX Warshati — Gestion d'atelier";
}

interface I18nValue {
  lang: Lang;
  dir: Dir;
  setLang: (lang: Lang) => void;
  toggleLang: () => void;
  t: typeof T;
}

const Ctx = createContext<I18nValue>({
  lang: 'ar', dir: 'rtl', setLang: () => {}, toggleLang: () => {}, t: T,
});

export function I18nProvider({ children }: { children: ReactNode }) {
  const [lang, setLangState] = useState<Lang>(readStored);
  currentLang = lang;
  currentDir = lang === 'ar' ? 'rtl' : 'ltr';
  // Apply synchronously on first render so a stored "fr" never flashes RTL.
  if (typeof document !== 'undefined') applyDocument(lang);
  useEffect(() => {
    applyDocument(lang);
    try { localStorage.setItem(STORAGE_KEY, lang); } catch { /* private mode */ }
  }, [lang]);
  const setLang = useCallback((next: Lang) => setLangState(next), []);
  const toggleLang = useCallback(
    () => setLangState(prev => (prev === 'ar' ? 'fr' : 'ar')), []);
  const value = useMemo<I18nValue>(
    () => ({ lang, dir: lang === 'ar' ? 'rtl' : 'ltr', setLang, toggleLang, t: T }),
    [lang, setLang, toggleLang]);
  return <Ctx.Provider value={value}>{children}</Ctx.Provider>;
}

export function useI18n() {
  return useContext(Ctx);
}
