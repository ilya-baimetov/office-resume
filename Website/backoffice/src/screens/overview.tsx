import { useQuery } from "@tanstack/react-query";
import { Download, Laptop, UsersRound, CreditCard, ArrowUpRight, RefreshCw } from "lucide-react";
import { Link } from "react-router-dom";
import { Button } from "@/components/ui/button";
import { office } from "@/lib/dataProvider";

const integer = new Intl.NumberFormat("en-US");
const shortDate = new Intl.DateTimeFormat("en-US", { month: "short", day: "numeric", timeZone: "UTC" });
const updated = new Intl.DateTimeFormat("en-US", { hour: "numeric", minute: "numeric" });

export function Overview() {
  const { data, error, isFetching, refetch } = useQuery({ queryKey: ["office-summary"], queryFn: office.summary });
  const m = data?.metrics;
  const stats = [
    { name: "Downloads", amount: m?.downloads, context: m ? `${integer.format(m.website)} website · ${integer.format(m.in_app)} in-app` : "", icon: Download, to: "/downloads" },
    { name: "Linked installs", amount: m?.installed, context: m ? `${integer.format(m.activated)} activated` : "", icon: Laptop, to: "/installations" },
    { name: "Verified accounts", amount: m?.users, context: m ? `${integer.format(m.grants)} complimentary` : "", icon: UsersRound, to: "/accounts" },
    { name: "Paid accounts", amount: m?.paid_accounts, context: "All time", icon: CreditCard, to: "/checkouts" },
  ];
  const weeks = [...(data?.funnel ?? [])].reverse();
  const peak = Math.max(4, ...weeks.map(week => Math.max(week.website, week.installed)));
  const scale = Math.ceil(peak / 4) * 4;

  return <div className="screen">
    <div className="screen-heading">
      <div><h1>Overview</h1><p>Downloads, access, and purchases at a glance.</p></div>
      <div className="screen-actions">
        {data && <span className="updated">Updated {updated.format(data.generatedAt)}</span>}
        <Button variant="outline" onClick={() => void refetch()} disabled={isFetching} aria-busy={isFetching}>
          <RefreshCw aria-hidden="true" className={isFetching ? "is-spinning" : ""} />
          {isFetching ? "Refreshing…" : "Refresh metrics"}
        </Button>
      </div>
    </div>
    {error && <p className="feedback error" role="alert">{error.message}</p>}
    <section className="stat-grid" aria-label="All-time metrics">
      {stats.map(item => <Link to={item.to} className="stat-card" key={item.name}>
        <div className="stat-top"><div className="stat-icon"><item.icon size={19} /></div><ArrowUpRight size={16} className="stat-arrow" /></div>
        <div className="stat-number">{item.amount == null ? "—" : integer.format(item.amount)}</div>
        <div className="stat-label">{item.name}</div><div className="stat-context">{item.context}</div>
      </Link>)}
    </section>
    <div className="dashboard-grid">
      <section className="surface chart-card">
        <div className="section-heading"><div><h2>Acquisition</h2><p>Website downloads and linked installs</p></div><span className="plain-tag">Last 8 weeks</span></div>
        <div className="chart" role="img" aria-label="Weekly website downloads and linked installs. Exact values are in the funnel table.">
          <div className="chart-axis">{[scale, scale * .75, scale * .5, scale * .25, 0].map(v => <span key={v}>{v}</span>)}</div>
          <div className="chart-plot">
            <div className="chart-lines">{Array.from({ length: 5 }, (_, i) => <i key={i} />)}</div>
            <div className="chart-weeks">
              {weeks.map(week => <div className="chart-week" key={week.week}>
                <div className="bars">
                  <span className="bar downloads-bar" style={{ height: `${week.website / scale * 100}%` }} title={String(week.website)} />
                  <span className="bar installs-bar" style={{ height: `${week.installed / scale * 100}%` }} title={String(week.installed)} />
                </div>
                <span className="week-label">{shortDate.format(week.week)}</span>
              </div>)}
            </div>
          </div>
        </div>
        <div className="legend"><span><i className="downloads-bar" /> Website downloads</span><span><i className="installs-bar" /> Linked installs</span></div>
      </section>
      <section className="surface allocation-card">
        <div className="section-heading"><div><h2>Launch allocation</h2><p>Discounts used by plan</p></div></div>
        <div className="allocation-list">
          {(["monthly", "yearly", "lifetime"] as const).map((plan, i) => <div key={plan} className="allocation-row">
            <div><strong>{["Monthly", "Annual", "Lifetime"][i]}</strong><span>{m?.[plan] ?? "—"} / 100</span></div>
            <progress max={100} value={m?.[plan] ?? 0} aria-label={`${plan} discounts used`} />
          </div>)}
        </div>
        <Link className="card-link" to="/checkouts">View checkouts <ArrowUpRight size={15} /></Link>
      </section>
    </div>
    <section className="surface funnel-card">
      <div className="section-heading"><div><h2>Weekly conversion funnel</h2><p>Trials and paid accounts follow the week of their first linked download.</p></div><span className="plain-tag">UTC</span></div>
      <div className="table-scroll"><table className="report-table"><thead><tr>
        <th scope="col">Week of</th><th scope="col">Website downloads</th><th scope="col">Linked installs</th><th scope="col">Verified trials</th><th scope="col">Paid accounts</th><th scope="col">Updater downloads</th>
      </tr></thead><tbody>{data?.funnel.map(week => <tr key={week.week}>
        <th scope="row">{shortDate.format(week.week)}</th><td>{week.website}</td><td>{week.installed}</td><td>{week.trials}</td><td>{week.paid}</td><td>{week.updater}</td>
      </tr>)}</tbody></table></div>
    </section>
  </div>;
}
