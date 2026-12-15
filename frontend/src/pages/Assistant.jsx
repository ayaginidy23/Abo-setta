// Assistant.jsx - chat with the AI agent; every step (tables, SQL, retries) is shown live
import { useState } from "react";
import { Sparkles, Send, ThumbsUp, ThumbsDown } from "lucide-react";
import { streamChat, postJSON } from "../api.js";
import { useT } from "../i18n.jsx";
import { Card, Table, autoColumns, BarBox, LineBox } from "../components.jsx";

function Answer({ turn }) {
  const t = useT();
  const [vote, setVote] = useState(null);
  const sendVote = async (v) => {
    if (!turn.runId) return;
    await postJSON(`/api/chat/${turn.runId}/feedback`, { feedback: v });
    setVote(v);
  };
  const r = turn.result;
  return (
    <Card title={<span dir="auto">{turn.question}</span>} right={turn.seconds && <span className="muted">{turn.seconds}s</span>}>
      <ol className="steps" dir="ltr">
        {turn.steps.map((s, i) => <li key={i} className={s.error ? "step-error" : ""}><span>{s.t}s</span>{s.message}</li>)}
      </ol>
      {turn.sql && <pre className="sql">{turn.sql}</pre>}
      {r && r.chart?.type === "bar" && <BarBox data={r.rows} x={r.chart.x} bars={[{ key: r.chart.y }]} height={240} />}
      {r && r.chart?.type === "line" && <LineBox data={r.rows} x={r.chart.x} lines={[{ key: r.chart.y }]} height={240} />}
      {r && <Table rows={r.rows} columns={autoColumns(r.rows)} max={50} />}
      {turn.answer && <p className="answer" dir="auto">{turn.answer}</p>}
      {turn.error && <div className="error">{turn.error}</div>}
      {turn.done && turn.answer && (
        <div className="vote">
          {t("wasCorrect")}
          <button className={vote === "up" ? "on" : ""} onClick={() => sendVote("up")}><ThumbsUp size={14} /> {t("teach")}</button>
          <button className={vote === "down" ? "on" : ""} onClick={() => sendVote("down")}><ThumbsDown size={14} /></button>
        </div>
      )}
    </Card>
  );
}

export default function Assistant() {
  const t = useT();
  const [question, setQuestion] = useState("");
  const [turns, setTurns] = useState([]);
  const [busy, setBusy] = useState(false);

  const ask = async (q) => {
    if (!q.trim() || busy) return;
    setBusy(true);
    setQuestion("");
    const turn = { question: q, steps: [], sql: null, result: null, answer: null, error: null, done: false };
    setTurns((all) => [turn, ...all]);
    const update = (patch) => setTurns((all) => [{ ...all[0], ...patch(all[0]) }, ...all.slice(1)]);
    try {
      await streamChat(q, (e) => {
        if (e.type === "step") update((x) => ({ steps: [...x.steps, e] }));
        if (e.type === "sql") update(() => ({ sql: e.sql }));
        if (e.type === "result") update(() => ({ result: e }));
        if (e.type === "answer") update(() => ({ answer: e.text }));
        if (e.type === "error") update(() => ({ error: e.message }));
        if (e.type === "done") update(() => ({ done: true, runId: e.run_id, seconds: e.seconds }));
      });
    } catch (err) {
      update(() => ({ error: String(err), done: true }));
    }
    setBusy(false);
  };

  return (
    <>
      <div className="page-head"><div>
        <h1><Sparkles size={22} className="gold" /> {t("assistantTitle")}</h1>
        <p className="muted">{t("assistantSub")}</p>
      </div></div>
      <div className="ask">
        <input dir="auto" value={question} placeholder={t("askPlaceholder")}
               onChange={(e) => setQuestion(e.target.value)} onKeyDown={(e) => e.key === "Enter" && ask(question)} />
        <button disabled={busy} onClick={() => ask(question)}><Send size={16} /> {busy ? t("thinking") : t("ask")}</button>
      </div>
      <div className="chips">
        {["ex1", "ex2", "ex3", "ex4"].map((k) => <button key={k} dir="auto" disabled={busy} onClick={() => ask(t(k))}>{t(k)}</button>)}
      </div>
      {busy && <p className="muted">{t("slowNote")}</p>}
      {turns.map((turn, i) => <Answer key={turns.length - i} turn={turn} />)}
    </>
  );
}