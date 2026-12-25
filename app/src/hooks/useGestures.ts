import { useRef, useState } from 'react';
import type { PointerEvent as ReactPointerEvent, CSSProperties } from 'react';

/** Gestures toggle (Settings → Appearance, device-local):
    data-gestures="off" on <html> disables every gesture hook. */
const gesturesOn = () =>
  typeof document === 'undefined' ||
  document.documentElement.dataset.gestures !== 'off';

const isRtl = () =>
  typeof document !== 'undefined' && document.documentElement.dir !== 'ltr';

/**
 * Pull-down-to-dismiss gesture for modal dialogs.
 * Attach `handleProps` to the grab bar / header, and spread `boxStyle` on the modal box.
 */
export function useModalPullDismiss(onClose: () => void, threshold = 96) {
  const startY = useRef<number | null>(null);
  const pointerId = useRef<number | null>(null);
  const [offsetY, setOffsetY] = useState(0);
  const [dragging, setDragging] = useState(false);

  const onPointerDown = (e: ReactPointerEvent<HTMLElement>) => {
    if (!gesturesOn()) return;
    if ((e.target as HTMLElement).closest('button, a, input, select, textarea')) return;
    startY.current = e.clientY;
    pointerId.current = e.pointerId;
    setDragging(true);
    try { e.currentTarget.setPointerCapture(e.pointerId); } catch { /* ignore */ }
  };

  const onPointerMove = (e: ReactPointerEvent<HTMLElement>) => {
    if (startY.current === null || e.pointerId !== pointerId.current) return;
    const dy = e.clientY - startY.current;
    // Slight resistance on upward drag, smooth follow downward.
    setOffsetY(dy > 0 ? dy : dy * 0.12);
  };

  const finish = (e: ReactPointerEvent<HTMLElement>) => {
    if (startY.current === null || e.pointerId !== pointerId.current) return;
    const dy = e.clientY - startY.current;
    startY.current = null;
    pointerId.current = null;
    setDragging(false);
    if (dy >= threshold) {
      setOffsetY(0);
      onClose();
    } else {
      setOffsetY(0);
    }
  };

  const boxStyle: CSSProperties = {
    transform: offsetY ? `translate3d(0, ${Math.round(offsetY)}px, 0)` : undefined,
    opacity: offsetY > 0 ? Math.max(0.45, 1 - offsetY / 380) : undefined,
    transition: dragging
      ? 'none'
      : 'transform 0.24s cubic-bezier(0.22, 1, 0.36, 1), opacity 0.2s ease',
  };

  return {
    handleProps: {
      onPointerDown,
      onPointerMove,
      onPointerUp: finish,
      onPointerCancel: finish,
    },
    boxStyle,
  };
}

/**
 * Horizontal swipe gesture to dismiss toast notifications (RTL/LTR aware) or tap to dismiss.
 */
export function useSwipeDismissX(onDismiss: () => void, threshold = 72) {
  const startX = useRef<number | null>(null);
  const pointerId = useRef<number | null>(null);
  const [offsetX, setOffsetX] = useState(0);
  const [dragging, setDragging] = useState(false);

  const onPointerDown = (e: ReactPointerEvent<HTMLElement>) => {
    if (!gesturesOn()) return;
    startX.current = e.clientX;
    pointerId.current = e.pointerId;
    setDragging(true);
    try { e.currentTarget.setPointerCapture(e.pointerId); } catch { /* ignore */ }
  };

  const onPointerMove = (e: ReactPointerEvent<HTMLElement>) => {
    if (startX.current === null || e.pointerId !== pointerId.current) return;
    setOffsetX(e.clientX - startX.current);
  };

  const finish = (e: ReactPointerEvent<HTMLElement>) => {
    if (startX.current === null || e.pointerId !== pointerId.current) return;
    const dx = e.clientX - startX.current;
    startX.current = null;
    pointerId.current = null;
    setDragging(false);
    if (Math.abs(dx) >= threshold) {
      setOffsetX(0);
      onDismiss();
    } else {
      setOffsetX(0);
    }
  };

  const style: CSSProperties = {
    transform: offsetX ? `translate3d(${Math.round(offsetX)}px, 0, 0)` : undefined,
    opacity: offsetX ? Math.max(0.25, 1 - Math.abs(offsetX) / 220) : undefined,
    transition: dragging
      ? 'none'
      : 'transform 0.2s cubic-bezier(0.22, 1, 0.36, 1), opacity 0.18s ease',
  };

  return {
    gestureProps: {
      onPointerDown,
      onPointerMove,
      onPointerUp: finish,
      onPointerCancel: finish,
    },
    style,
  };
}

/**
 * Horizontal swipe detector (RTL/LTR aware) for switching between adjacent tabs
 * or collapsing an expanded sidebar drawer.
 * Ignores gestures that start inside inputs, sliders, or horizontally scrollable tables.
 */
export function useHorizontalSwipe(
  onNext: () => void,
  onPrev: () => void,
  threshold = 56,
) {
  const start = useRef<{ x: number; y: number } | null>(null);

  const onPointerDown = (e: ReactPointerEvent<HTMLElement>) => {
    if (!gesturesOn()) return;
    // Only handle touch / pen swipes for tab paging so mouse text selection works normally.
    if (e.pointerType === 'mouse') return;
    const target = e.target as HTMLElement;
    if (target.closest('input, textarea, select, .gm-table-scroll, .gm-modbar, .gm-toolbar')) {
      return;
    }
    start.current = { x: e.clientX, y: e.clientY };
  };

  const onPointerUp = (e: ReactPointerEvent<HTMLElement>) => {
    if (!start.current) return;
    const dx = e.clientX - start.current.x;
    const dy = e.clientY - start.current.y;
    start.current = null;
    if (Math.abs(dx) < threshold || Math.abs(dx) < Math.abs(dy) * 1.4) return;
    // RTL: swiping right advances to the next tab (mirrors Alt+Left/Right shortcut).
    const swipeNext = isRtl() ? dx > 0 : dx < 0;
    if (swipeNext) onNext();
    else onPrev();
  };

  const onPointerCancel = () => {
    start.current = null;
  };

  return { onPointerDown, onPointerUp, onPointerCancel };
}
