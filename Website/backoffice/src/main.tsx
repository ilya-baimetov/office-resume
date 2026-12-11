import "./styles.css";
import { useEffect, useState, type ReactNode } from "react";
import { createRoot } from "react-dom/client";
import { useQuery } from "@tanstack/react-query";
import { CoreAdminContext, CoreAdminUI, CustomRoutes, Resource, localStorageStore } from "ra-core";
import { NavLink, Route, useLocation } from "react-router-dom";
import {
  LayoutDashboard, UsersRound, Gift, Download, Laptop, LifeBuoy, CreditCard, Repeat2,
  Moon, Sun, LogOut, Menu, X,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { dataProvider, office, resources, signInPath } from "@/lib/dataProvider";
import { i18nProvider } from "@/lib/i18nProvider";
import { Records } from "@/screens/records";
import { Overview } from "@/screens/overview";
import { Pill } from "@/screens/ui";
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
  const [compact, setCompact] = useState(false);
  const [dark, setDark] = useState(() => document.documentElement.classList.contains("dark"));
  const { data, error } = useQuery({ queryKey: ["office-session"], queryFn: office.session, retry: false });
  const current = navigation.flatMap(group => group.items).find(item => item.path === pathname || item.path !== "/" && pathname.startsWith(item.path + "/"))?.title
    ?? (pathname === "/stripe-check" ? "Stripe release check" : "Back office");
  const staging = data?.environment === "staging";
  useEffect(() => {
    if (!expanded) return;
    function closeMenu(event: KeyboardEvent) {
      if (event.key !== "Escape") return;
      setExpanded(false);
      document.getElementById("mobile-nav-toggle")?.focus();
    }
    document.addEventListener("keydown", closeMenu);
    return () => document.removeEventListener("keydown", closeMenu);
  }, [expanded]);
  useEffect(() => { document.title = `${current} · Office Resume`; }, [current]);

  function toggleTheme() {
    const next = !dark;
    document.documentElement.classList.toggle("dark", next);
    try { localStorage.setItem("office-panel-theme", next ? "dark" : "light"); } catch {}
    setDark(next);
  }

  return <div className={`office-app ${compact ? "nav-compact" : ""}`}>
    <a className="skip-link" href="#main-content" onClick={event => { event.preventDefault(); document.getElementById("main-content")?.focus(); }}>Skip to content</a>
    {expanded && <button className="nav-scrim" aria-label="Close navigation" onClick={() => setExpanded(false)} />}
    <aside id="site-navigation" className={`sidebar ${expanded ? "sidebar-open" : ""}`} aria-label="Back office sidebar">
      <NavLink to="/" className="brand" aria-label="Office Resume back office" title="Office Resume back office" onClick={() => setExpanded(false)}>
        <img src="/favicon.svg" width={28} height={28} alt="" /><div><strong>Office Resume</strong><span>Back office</span></div>
      </NavLink>
      <nav className="main-nav" aria-label="Main navigation">{navigation.map(group => <div className="nav-group" key={group.label}>
        {group.label && <div className="nav-label">{group.label}</div>}
        {group.items.map(item => <NavLink to={item.path} key={item.path} end={item.path === "/"} aria-label={item.title} title={item.title} onClick={() => setExpanded(false)}
          className={({ isActive }) => `nav-link ${isActive ? "active" : ""}`}><item.icon size={18} /><span>{item.title}</span></NavLink>)}
      </div>)}</nav>
      <form className="sidebar-foot" method="post" action="/admin/sign-out">
        <button type="submit" className="nav-link" aria-label="Sign out" title="Sign out"><LogOut size={18} /><span>Sign out</span></button>
      </form>
    </aside>
    <div className="shell">
      <header className="topbar">
        <Button size="icon" variant="ghost" id="mobile-nav-toggle" className="toggle-mobile" aria-controls="site-navigation" aria-expanded={expanded}
          aria-label={expanded ? "Close menu" : "Open menu"} onClick={() => setExpanded(!expanded)}>{expanded ? <X /> : <Menu />}</Button>
        <Button size="icon" variant="ghost" className="toggle-desktop" aria-controls="site-navigation" aria-expanded={!compact}
          aria-label={compact ? "Expand sidebar" : "Collapse sidebar"} onClick={() => setCompact(!compact)}><Menu /></Button>
        <div className="breadcrumb"><span>Back office</span><i>/</i><strong>{current}</strong></div>
        <div className="topbar-right">
          {data && <Pill className="environment" tone={staging ? "soft" : "ink"}>{staging ? "Staging" : "Production"}</Pill>}
          <Button size="icon" variant="ghost" aria-label={dark ? "Use light theme" : "Use dark theme"}
            onClick={toggleTheme}>{dark ? <Sun /> : <Moon />}</Button>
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
const store = localStorageStore();

createRoot(document.getElementById("root")!).render(
  <CoreAdminContext dataProvider={dataProvider} i18nProvider={i18nProvider} store={store}>
    <CoreAdminUI layout={Shell} dashboard={Overview} loginPage={false} disableTelemetry>
      {resources.map(name => <Resource name={name} key={name} list={pages[name]}
        show={name === "accounts" ? AccountDetails : name === "incidents" ? IncidentDetails : undefined} />)}
      <CustomRoutes>
        <Route path="/free" element={<Records key="free" name="free" />} />
        <Route path="/stripe-check" element={<StripeReleaseCheck />} />
      </CustomRoutes>
    </CoreAdminUI>
  </CoreAdminContext>,
);
