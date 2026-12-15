// App.jsx - top navigation (icons on top), notifications, language and theme switches
import { useEffect, useRef, useState } from "react";
import { LayoutDashboard, Sparkles, ArrowLeftRight, FlaskConical, Users, ShieldCheck, Bell, Sun, Moon, Languages } from "lucide-react";
import { AppContext, useT, useApp } from "./i18n.jsx";
import { getJSON } from "./api.js";
import { BRAND } from "./brand.js";
import { NotificationItem } from "./components.jsx";
import Overview from "./pages/Overview.jsx";
import Assistant from "./pages/Assistant.jsx";
import Matching from "./pages/Matching.jsx";
import Insights from "./pages/Insights.jsx";
import AiLab from "./pages/AiLab.jsx";
import Quality from "./pages/Quality.jsx";

const PAGES = [
  { id: "overview", icon: LayoutDashboard, component: Overview },
  { id: "assistant", icon: Sparkles, component: Assistant },
  { id: "matching", icon: ArrowLeftRight, component: Matching },
  { id: "ailab", icon: FlaskConical, component: AiLab },
  { id: "insights", icon: Users, component: Insights },
  { id: "quality", icon: ShieldCheck, component: Quality },
];

function Bellmenu({ items }) {
  const t = useT();
  const [open, setOpen] = useState(false);
  const ref = useRef(null);
  useEffect(() => {                                   // close when clicking outside
    const close = (e) => ref.current && !ref.current.contains(e.target) && setOpen(false);
    document.addEventListener("mousedown", close);
    return () => document.removeEventListener("mousedown", close);
  }, []);
  const urgent = items.filter((n) => n.level === "critical" || n.level === "warning").length;
  return (
    <div className="bell" ref={ref}>
      <button className="icon-btn" onClick={() => setOpen(!open)} title={t("notifications")}>
        <Bell size={18} />{urgent > 0 && <span className="dot">{urgent}</span>}
      </button>
      {open && (
        <div className="dropdown">
          <div className="dropdown-head">{t("notifications")}</div>
          {items.length ? items.map((n, i) => <NotificationItem key={i} n={n} />) : <p className="muted">{t("noNotifications")}</p>}
        </div>
      )}
    </div>
  );
}

function Shell() {
  const t = useT();
  const { lang, setLang, theme, setTheme, page, setPage, notifications } = useApp();
  const Current = PAGES.find((p) => p.id === page).component;
  return (
    <div className="app">
      <header className="topbar no-print">
        <div className="brand">
          <img src={BRAND.logo} alt="logo" className="logo-img"
               onError={(e) => { e.currentTarget.style.display = "none"; }} />
          <span>{lang === "ar" ? BRAND.name_ar : BRAND.name_en}</span>
        </div>
        <nav className="tabs">
          {PAGES.map(({ id, icon: Icon }) => (
            <button key={id} className={page === id ? "active" : ""} onClick={() => setPage(id)}>
              <Icon size={18} /><span>{t(`nav_${id}`)}</span>
            </button>
          ))}
        </nav>
        <div className="actions">
          <Bellmenu items={notifications} />
          <button className="pill" onClick={() => setLang(lang === "en" ? "ar" : "en")}>
            <Languages size={16} />{lang === "en" ? "العربية" : "English"}
          </button>
          <button className="icon-btn" onClick={() => setTheme(theme === "light" ? "dark" : "light")}
                  title={theme === "light" ? t("dark") : t("light")}>
            {theme === "light" ? <Moon size={18} /> : <Sun size={18} />}
          </button>
        </div>
      </header>
      <main className="content"><Current /></main>
    </div>
  );
}

export default function App() {
  const saved = (k, d) => { try { return localStorage.getItem(k) || d; } catch { return d; } };
  const [lang, setLang] = useState(saved("lang", "en"));
  const [theme, setTheme] = useState(saved("theme", "light"));
  const [page, setPage] = useState("overview");
  const [notifications, setNotifications] = useState([]);

  useEffect(() => {                                   // apply language direction + theme to the page
    document.documentElement.lang = lang;
    document.documentElement.dir = lang === "ar" ? "rtl" : "ltr";
    document.title = lang === "ar" ? BRAND.name_ar : BRAND.name_en;     // browser tab title
    try { localStorage.setItem("lang", lang); localStorage.setItem("theme", theme); } catch { /* ignore */ }
  }, [lang, theme]);

  useEffect(() => { getJSON("/api/notifications").then(setNotifications).catch(() => setNotifications([])); }, [page]);

  const value = { lang, setLang, theme, setTheme, page, setPage, notifications };
  return <AppContext.Provider value={value}><Shell /></AppContext.Provider>;
}