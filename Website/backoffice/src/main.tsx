import "@fontsource-variable/inter";
import "@fontsource-variable/fraunces";
import "./styles.css";
import { useEffect, useState, type ReactNode } from "react";
import { createRoot } from "react-dom/client";
import { useQuery } from "@tanstack/react-query";
import { Admin } from "@/components/admin/admin";
import { CustomRoutes, Resource } from "ra-core";
import { NavLink, Route, useLocation } from "react-router-dom";
import {
  LayoutDashboard, UsersRound, Gift, Download, Laptop, LifeBuoy, CreditCard, Repeat2,
  Moon, Sun, LogOut, Menu, X,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { dataProvider, office, resources, signInPath } from "@/lib/dataProvider";
import { Records } from "@/screens/records";
import { Overview } from "@/screens/overview";
import { AccountDetails, IncidentDetails, StripeReleaseCheck } from "@/screens/admin-tools";

const navigation = [
  { label: "", items: [{ path: "/", title: "Overview", icon: LayoutDashboard }] },
  { label: "People", items: [{ path: "/accounts", title: "Accounts", icon: UsersRound }, { path: "/free", title: "Free Users", icon: Gift }] },
  { label: "Activity", items: [{ path: "/downloads", title: "Downloads", icon: Download },
    { path: "/installations", title: "Installations", icon: Laptop }, { path: "/incidents", title: "Incidents", icon: LifeBuoy }] },
  { label: "Billing", items: [{ path: "/checkouts", title: "Checkouts", icon: CreditCard }, { path: "/subscriptions", title: "Subscriptions", icon: Repeat2 }] },
];

function Shell({ children }: { children: ReactNode }) {
  const { pathname } = useLocation();
  const [expanded, setExpanded] = useState(false);
  const [dark, setDark] = useState(() => {
    const choice = localStorage.getItem("office-panel-theme");
    return choice ? choice === "dark" : matchMedia("(prefers-color-scheme: dark)").matches;
  });
  const { data, error } = useQuery({ queryKey: ["office-session"], queryFn: office.session, retry: false });
  const host = location.hostname;
  const environment = host === "officeresume.com" ? "Production" : host.endsWith(".previews.officeresume.com") ? "Staging" : "Local preview";
  const current = navigation.flatMap(group => group.items).find(item => item.path === pathname || item.path !== "/" && pathname.startsWith(item.path + "/"))?.title
    ?? (pathname === "/stripe-check" ? "Stripe release check" : "Back office");
  useEffect(() => {
    document.documentElement.classList.toggle("office-dark", dark);
    localStorage.setItem("office-panel-theme", dark ? "dark" : "light");
  }, [dark]);
  useEffect(() => { setExpanded(false); document.title = `${current} · Office Resume`; }, [current]);

  return <div className="office-app">
    <a className="skip-link" href="#main-content" onClick={event => { event.preventDefault(); document.getElementById("main-content")?.focus(); }}>Skip to content</a>
    {expanded && <button className="nav-scrim" aria-label="Close navigation" onClick={() => setExpanded(false)} />}
    <aside id="site-navigation" className={`sidebar ${expanded ? "sidebar-open" : ""}`} aria-label="Back office sidebar">
      <NavLink to="/" className="brand" onClick={() => setExpanded(false)}>
        <img src="/favicon.svg" width={36} height={36} alt="" /><div><strong>Office Resume</strong><span>Back office</span></div>
      </NavLink>
      <nav className="main-nav" aria-label="Main navigation">{navigation.map(group => <div className="nav-group" key={group.label}>
        {group.label && <div className="nav-label">{group.label}</div>}
        {group.items.map(item => <NavLink to={item.path} key={item.path} end={item.path === "/"}
          className={({ isActive }) => `nav-link ${isActive ? "active" : ""}`}><item.icon size={18} /><span>{item.title}</span></NavLink>)}
      </div>)}</nav>
      <form className="sidebar-foot" method="post" action="/admin/sign-out">
        <Button type="submit" className="nav-link w-full justify-start" variant="ghost"><LogOut size={18} /> Sign out</Button>
      </form>
    </aside>
    <div className="shell">
      <header className="topbar">
        <Button size="icon" variant="ghost" className="toggle-nav" aria-controls="site-navigation" aria-expanded={expanded}
          aria-label={expanded ? "Close menu" : "Open menu"} onClick={() => setExpanded(!expanded)}>{expanded ? <X /> : <Menu />}</Button>
        <div className="breadcrumb"><span>Back office</span><i>/</i><strong>{current}</strong></div>
        <div className="topbar-right">
          <span className={`environment ${environment === "Production" ? "production" : ""}`}><i />{environment}</span>
          <Button size="icon" variant="ghost" aria-label={dark ? "Use light theme" : "Use dark theme"}
            onClick={() => setDark(!dark)}>{dark ? <Sun /> : <Moon />}</Button>
          {data?.email && <span className="avatar" aria-label={`Admin session for ${data.email}`} title={data.email}>
            {data.email.charAt(0).toUpperCase()}</span>}
        </div>
      </header>
      <main id="main-content" tabIndex={-1}>
        {error && <p className="feedback error shell-error" role="alert">Your admin session could not be checked. <a href={signInPath}>Open the sign-in page</a></p>}
        {children}
      </main>
    </div>
  </div>;
}

const pages = Object.fromEntries(resources.map(name => [name, function Page() { return <Records key={name} name={name} />; }]));

createRoot(document.getElementById("root")!).render(
  <Admin dataProvider={dataProvider} layout={Shell} dashboard={Overview} loginPage={false} disableTelemetry>
    {resources.map(name => <Resource name={name} key={name} list={pages[name]}
      show={name === "accounts" ? AccountDetails : name === "incidents" ? IncidentDetails : undefined} />)}
    <CustomRoutes>
      <Route path="/free" element={<Records key="free" name="free" />} />
      <Route path="/stripe-check" element={<StripeReleaseCheck />} />
    </CustomRoutes>
  </Admin>,
);
