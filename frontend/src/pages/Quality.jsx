// Quality.jsx - data quality checks, pipeline run log, AI agent history and quarantine
import { ShieldCheck } from "lucide-react";
import { getJSON } from "../api.js";
import { useT } from "../i18n.jsx";
import { Card, Table, Badge, useData, Loading } from "../components.jsx";

const load = async () => {
  const [quality, runs, agentRuns] = await Promise.all([
    getJSON("/api/quality"), getJSON("/api/pipeline/runs"), getJSON("/api/agent/runs")]);
  return { quality, runs, agentRuns };
};
const SEV = { critical: "bad", warning: "warn", info: "" };

export default function Quality() {
  const t = useT();
  const state = useData(load);
  if (!state.data) return <Loading state={state} />;
  const { quality, runs, agentRuns } = state.data;

  return (
    <>
      <div className="page-head"><div>
        <h1><ShieldCheck size={22} className="gold" /> {t("qualityTitle")}</h1>
        <p className="muted">{t("qualitySub", { n: quality.latest.length })}</p>
      </div></div>

      <Card title={t("checksTitle")}>
        <Table rows={quality.latest} columns={[
          { key: "check_name", label: t("check") },
          { key: "severity", label: t("severity"), render: (r) => <Badge tone={SEV[r.severity]}>{t(r.severity)}</Badge> },
          { key: "failed_rows", label: t("failed"), num: true },
          { key: "total_rows", label: t("total"), num: true },
          { key: "fail_pct", label: t("failPct"), num: true, digits: 1 },
          { key: "description", label: t("meaning") },
        ]} />
      </Card>

      <div className="grid-2">
        <Card title={t("pipelineLog")}>
          <Table rows={runs} max={40} columns={[
            { key: "run_id", label: t("run") }, { key: "step", label: t("step") },
            { key: "status", label: t("status"), render: (r) => <Badge tone={r.status === "ok" ? "good" : "bad"}>{r.status}</Badge> },
            { key: "seconds", label: t("seconds"), num: true, digits: 1 },
          ]} />
        </Card>
        <Card title={t("agentHistory")}>
          <Table rows={agentRuns} max={40} columns={[
            { key: "question", label: t("question") },
            { key: "status", label: t("status"), render: (r) => <Badge tone={r.status === "answered" ? "good" : "bad"}>{r.status}</Badge> },
            { key: "attempts", label: t("attempts"), num: true },
            { key: "seconds", label: t("seconds"), num: true, digits: 1 },
            { key: "feedback", label: t("feedback") },
          ]} />
        </Card>
      </div>

      <Card title={t("quarantineTitle")}>
        <Table rows={quality.quarantine} columns={[
          { key: "table_name", label: t("table") }, { key: "reason", label: t("reason") }, { key: "rows", label: t("rows"), num: true },
        ]} />
      </Card>
    </>
  );
}