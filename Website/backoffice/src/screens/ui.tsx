import type { ReactNode } from "react";

export function PageHeader({ kicker, title, meta, actions }: {
  kicker: string; title: ReactNode; meta?: ReactNode; actions?: ReactNode;
}) {
  return <div className="screen-heading">
    <div>
      <div className="vl-kicker">{kicker}</div>
      <h1 className="vl-bar">{title}</h1>
      {meta && <p>{meta}</p>}
    </div>
    {actions && <div className="screen-actions">{actions}</div>}
  </div>;
}

export function PanelHeading({ kicker, title, meta, actions }: {
  kicker: string; title: string; meta?: ReactNode; actions?: ReactNode;
}) {
  return <header className="section-heading">
    <div>
      <div className="vl-kicker">{kicker}</div>
      <h2>{title}</h2>
      {meta && <p>{meta}</p>}
    </div>
    {actions}
  </header>;
}

export function Pill({ tone = "muted", children, className = "" }: {
  tone?: "ink" | "soft" | "crimson" | "muted"; children: ReactNode; className?: string;
}) {
  return <span className={`status-pill ${tone} ${className}`}>{children}</span>;
}
