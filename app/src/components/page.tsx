import type { ReactNode } from 'react';
import { Toolbar, ToolButton } from './layout';

/** One header button of a Page, defined by data only:
    { color, title, icon, callback } plus optional state.
    Tabs and actions are the same thing — a tab is a button
    with active=true on the current one. */
export type PageButton =
  | { separator: true }
  | {
      separator?: false;
      color: string;
      title: string;
      icon: string;
      callback: () => void;
      active?: boolean;
      disabled?: boolean;
      badge?: number | string;
      hot?: boolean;
    };

/** Page: Silwane structure for every screen.
    Header = toolbar strip of PageButtons (tabs + actions),
    content = children, info = bottom bar (totals/details on
    the start side, selection/summary on the end side). */
export function Page({ buttons, children, info, infoRight }: {
  buttons: PageButton[];
  children: ReactNode;
  info?: ReactNode;
  infoRight?: ReactNode;
}) {
  return (
    <div className="gm-page">
      <Toolbar>
        {buttons.map((b, i) =>
          b.separator
            ? <span key={`sep-${i}`} className="gm-page__sep" aria-hidden />
            : (
              <ToolButton key={`${b.title}-${i}`} icon={b.icon} label={b.title}
                color={b.color} hot={b.hot} active={b.active}
                disabled={b.disabled} badge={b.badge} onClick={b.callback} />
            ))}
      </Toolbar>
      <div className="gm-page__content">{children}</div>
      {(info || infoRight) && (
        <footer className="gm-page__info">
          <div className="gm-page__info-start">{info}</div>
          <div className="gm-page__info-end">{infoRight}</div>
        </footer>
      )}
    </div>
  );
}

/** Info chip for the bottom bar: Σ Totaux / Détails / Sélection style. */
export function InfoChip({ children, onClick }: {
  children: ReactNode;
  onClick?: () => void;
}) {
  return onClick
    ? <button type="button" className="gm-infochip is-clickable" onClick={onClick}>{children}</button>
    : <span className="gm-infochip">{children}</span>;
}
