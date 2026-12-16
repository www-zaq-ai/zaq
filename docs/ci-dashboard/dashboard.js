"use strict";

const github = "https://github.com/www-zaq-ai/zaq";
const dataUrl = "https://raw.githubusercontent.com/www-zaq-ai/zaq/ci-metrics/dashboard.json";
const checks = {
  protobuf: "Protobuf bindings", format: "Format", credo: "Credo",
  native: "Native Postgres", paradedb: "ParadeDB", docs: "Build docs",
  chromium: "Chromium", firefox: "Firefox", webkit: "WebKit",
};
const workflows = { "elixir-ci.yml": "Elixir CI", "e2e.yml": "E2E" };
const fallbackLabels = {
  diff_unverified: "Diff unverified",
  empty_diff: "Empty diff",
  unmapped_paths: "Unmapped paths",
};
const number = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 });
const usd = new Intl.NumberFormat(undefined, { style: "currency", currency: "USD" });
const date = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short", timeZone: "UTC" });
const get = id => document.getElementById(id);
const minutes = seconds => seconds == null ? "—" : number.format(seconds / 60);
const text = (id, value) => { get(id).textContent = value; };

function el(tag, value) {
  const element = document.createElement(tag);
  if (value !== undefined) element.textContent = value;
  return element;
}

function runLink(id, label) {
  if (!Number.isSafeInteger(id) || id < 1) return el("span", "—");
  const link = el("a", label ?? `Run ${id}`);
  link.href = `${github}/actions/runs/${id}`;
  return link;
}

function table(id, rows, columns, emptyMessage) {
  const tbody = get(id);
  tbody.replaceChildren();
  for (const cells of rows) {
    const row = el("tr");
    for (const item of cells) {
      const cell = el("td");
      if (item instanceof Node) cell.append(item);
      else cell.textContent = item;
      if (typeof item === "number") cell.className = "numeric";
      row.append(cell);
    }
    tbody.append(row);
  }
  if (!rows.length) {
    const row = el("tr");
    const cell = el("td", emptyMessage);
    cell.colSpan = columns;
    row.append(cell);
    tbody.append(row);
  }
}

function showWeeks(weeks) {
  const chart = get("weekly-chart");
  if (!weeks.length) chart.append(el("p", "No recorded weeks yet."));
  const max = Math.max(1, ...weeks.map(week => week.actualSeconds));
  for (const week of weeks) {
    const projected = week.actualSeconds - week.proposedSavingsSeconds;
    const row = el("div");
    row.className = "week";
    const bars = el("div");
    bars.className = "bars";
    bars.setAttribute("aria-hidden", "true");
    for (const seconds of [week.actualSeconds, projected]) {
      const bar = el("div");
      bar.className = "bar";
      bar.style.width = `${100 * seconds / max}%`;
      bars.append(bar);
    }
    const values = el("span", `${minutes(week.actualSeconds)} / ${minutes(projected)}`);
    values.setAttribute("aria-label", `Observed ${minutes(week.actualSeconds)} minutes, projected ${minutes(projected)} minutes`);
    row.append(el("span", week.weekStart), bars, values);
    chart.append(row);
  }

  table("browser-weeks", weeks.map(week => [
    week.weekStart,
    ...["chromium", "firefox", "webkit"].map(browser => {
      const result = week.browsers[browser];
      return result ? minutes(result.seconds / result.runs) : "—";
    }),
  ]), 4, "No browser runs recorded.");
}

function showChecks(report) {
  table("worker-rows", report.workers.map(worker => [
    checks[worker.id], worker.os, worker.runs, worker.proposedSkips,
    minutes(worker.actualSeconds), minutes(worker.proposedSavingsSeconds), worker.missedFailures,
  ]), 7, "No observed workers.");

  const costs = ["Linux", "macOS"].map(os => {
    const workers = report.workers.filter(worker => worker.os === os);
    const observed = workers.reduce((sum, worker) => sum + worker.actualSeconds, 0) / 60;
    const saved = workers.reduce((sum, worker) => sum + worker.proposedSavingsSeconds, 0) / 60;
    const rate = report.rates[os];
    const amounts = `${number.format(observed)} min observed; ${number.format(saved)} min potential savings`;
    return `${os}: ${amounts}${rate == null ? "" : ` (${usd.format(saved * rate)} potential savings)`}`;
  });
  text("cost", costs.join(" · "));
}

function showRuns(runs, selected) {
  table("run-rows", runs.filter(run => selected === "all" || run.workflow === selected).map(run => [
    runLink(run.id, run.pullRequest ? `PR #${run.pullRequest} · attempt ${run.attempt}` : `Run ${run.id} · attempt ${run.attempt}`),
    workflows[run.workflow], date.format(new Date(run.createdAt)), run.mode,
    fallbackLabels[run.fallback] ?? (run.impacts.join(", ") || "—"), `${minutes(run.elapsedSeconds)} min`,
  ]), 6, "No runs for the selected workflow.");
}

async function load() {
  const response = await fetch(dataUrl, { cache: "no-cache" });
  if (response.status === 404) {
    text("status", "No metrics have been published yet.");
    return;
  }
  if (!response.ok) throw new Error("Unable to load metrics");
  const report = await response.json();
  if (report.version !== 1) throw new Error("Unknown report format");
  const { actualSeconds, proposedSavingsSeconds, missedFailures, missingWorkers } = report.totals;
  text("status", `Updated ${date.format(new Date(report.generatedAt))} UTC · Last ${report.windowDays} days`);
  text("total-runs", number.format(report.totalRuns));
  text("estimated-savings", `${minutes(proposedSavingsSeconds)} min` +
    (actualSeconds ? ` (${number.format(100 * proposedSavingsSeconds / actualSeconds)}%)` : ""));
  text("missed-failures", number.format(missedFailures));
  text("fallbacks", number.format(report.fallbackRuns));
  text("readiness", `${report.shadowRevisions} PR revisions with evidence from both workflows ` +
    `(${report.shadowRuns} shadow workflow runs over ${report.shadowDays} days). ` +
    "Review target: at least 100 representative PR revisions over two weeks.");
  text("data-coverage", `Latest ${report.scan.lookbackDays}-day scan: ${report.scan.missingEvidence} missing and ` +
    `${report.scan.invalidEvidence} invalid reports. ${missingWorkers} expected worker outcomes are missing in the reporting window.`);
  showWeeks(report.weeks);
  showChecks(report);
  table("missed-rows", report.missed.map(failure => [
    checks[failure.worker], failure.status.replaceAll("_", " "), runLink(failure.runId),
  ]), 3, "No failures observed in workers the candidate would have skipped.");
  showRuns(report.recentRuns, "all");
  get("workflow-filter").addEventListener("change", event => showRuns(report.recentRuns, event.target.value));
  get("report").hidden = false;
}

load().catch(() => text("status", "Metrics are unavailable. Try again later or check the collection runs."));
