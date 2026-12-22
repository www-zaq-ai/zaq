const { execFileSync } = require("node:child_process");
const { existsSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const { dashboard, dayMs, runRecord, workflows } = require("./metrics.cjs");

const artifactLimitBytes = 10 * 1024 * 1024;
const pageSize = 100;

class InvalidEvidence extends Error {}

async function request(url, options = {}) {
  const response = await fetch(url, { signal: AbortSignal.timeout(30_000), ...options });
  return response;
}

function githubApi(repository, token) {
  if (!/^[\w.-]+\/[\w.-]+$/.test(repository) || !token) {
    throw new Error("Missing GitHub repository or Actions token");
  }
  const base = `https://api.github.com/repos/${repository}`;
  const headers = {
    Accept: "application/vnd.github+json",
    Authorization: `Bearer ${token}`,
    "X-GitHub-Api-Version": "2022-11-28",
  };
  async function get(path) {
    const response = await request(`${base}${path}`, { headers, redirect: "error" });
    if (!response.ok) throw new Error(`GitHub API returned ${response.status} for ${path}`);
    return response.json();
  }
  async function* list(path, key, filters = {}) {
    for (let page = 1; ; page++) {
      const query = new URLSearchParams({ ...filters, per_page: pageSize, page });
      const result = await get(`${path}?${query}`);
      const items = result[key];
      yield* items;
      if (items.length < pageSize || page * pageSize >= result.total_count) return;
    }
  }
  async function archive(id) {
    const response = await request(`${base}/actions/artifacts/${id}/zip`, { headers, redirect: "manual" });
    if (response.status === 404 || response.status === 410) return null;
    const location = response.headers.get("location");
    if (response.status !== 302 || !location || new URL(location).protocol !== "https:") {
      throw new Error("Unexpected GitHub artifact download response");
    }
    // The signed storage URL does not need the GitHub token.
    const download = await request(location, { redirect: "error" });
    if (!download.ok) throw new Error(`Artifact storage returned ${download.status}`);
    const chunks = [];
    let size = 0;
    for await (const chunk of download.body) {
      size += chunk.length;
      if (size > artifactLimitBytes) throw new InvalidEvidence("CI evidence download exceeds size limit");
      chunks.push(chunk);
    }
    return Buffer.concat(chunks);
  }
  return { list, archive };
}

async function evidenceFor(api, run, staging) {
  const name = `ci-impact-evidence-${run.run_attempt}`;
  for await (const artifact of api.list(`/actions/runs/${run.id}/artifacts`, "artifacts", { name })) {
    if (artifact.name !== name || artifact.expired || artifact.size_in_bytes > artifactLimitBytes) continue;
    const archive = await api.archive(artifact.id);
    if (!archive) return null;

    // Read one fixed archive member to stdout. Never extract PR files into the worktree.
    const path = join(staging, "evidence.zip");
    writeFileSync(path, archive);
    try {
      const evidence = execFileSync("unzip", ["-p", path, "ci-evidence.json"], {
        maxBuffer: artifactLimitBytes,
        timeout: 15_000,
        stdio: ["ignore", "pipe", "ignore"],
      });
      return JSON.parse(evidence);
    } catch (error) {
      if (error.code === "ENOENT") throw error;
      throw new InvalidEvidence("Invalid CI evidence archive");
    }
  }
  return null;
}

function loadHistory(directory) {
  const history = new Map();
  for (const file of readdirSync(directory)) {
    if (!/^\d{4}-\d{2}\.json$/.test(file)) continue;
    for (const record of JSON.parse(readFileSync(join(directory, file), "utf8"))) {
      history.set(record.id, record);
    }
  }
  return history;
}

function saveHistory(directory, history, changedMonths) {
  for (const month of changedMonths) {
    const records = [...history.values()].filter(record => record.createdAt.startsWith(month))
      .sort((left, right) => left.id - right.id);
    writeFileSync(join(directory, `${month}.json`), `[\n${records.map(record => JSON.stringify(record)).join(",\n")}\n]\n`);
  }
}

function configuredRate(value) {
  const rate = Number(value);
  return value && Number.isFinite(rate) && rate >= 0 ? rate : null;
}

async function collect(api, directory, now, lookbackDays, rates) {
  const records = join(directory, "records");
  mkdirSync(records, { recursive: true });
  const history = loadHistory(records);
  const changedMonths = new Set();
  const seen = new Set();
  const scan = { lookbackDays, completedRuns: 0, missingEvidence: 0, invalidEvidence: 0 };
  const staging = mkdtempSync(join(tmpdir(), "zaq-ci-evidence-"));
  try {
    for (const workflow of Object.keys(workflows)) {
      // Short windows stay under the Actions API's search result cap on backfills.
      for (let offset = 0; offset < lookbackDays; offset += 3) {
        const from = new Date(now.getTime() - Math.min(lookbackDays, offset + 3) * dayMs).toISOString();
        const to = new Date(now.getTime() - offset * dayMs).toISOString();
        const filters = { event: "pull_request", status: "completed", created: `${from}..${to}` };
        for await (const run of api.list(`/actions/workflows/${workflow}/runs`, "workflow_runs", filters)) {
          if (seen.has(run.id)) continue;
          seen.add(run.id);
          scan.completedRuns++;
          if (history.get(run.id)?.attempt >= run.run_attempt) continue;
          let evidence;
          try {
            evidence = await evidenceFor(api, run, staging);
          } catch (error) {
            // Unreadable archives are missing observations, not failed checks.
            if (!(error instanceof InvalidEvidence)) throw error;
            scan.invalidEvidence++;
            continue;
          }
          if (!evidence) {
            scan.missingEvidence++;
            continue;
          }
          const jobs = [];
          for await (const job of api.list(`/actions/runs/${run.id}/attempts/${run.run_attempt}/jobs`, "jobs")) {
            jobs.push(job);
          }
          try {
            const record = runRecord(workflow, run, evidence, jobs);
            history.set(record.id, record);
            changedMonths.add(record.createdAt.slice(0, 7));
          } catch {
            scan.invalidEvidence++;
          }
        }
      }
    }
  } finally {
    rmSync(staging, { recursive: true, force: true });
  }
  saveHistory(records, history, changedMonths);
  const snapshot = dashboard([...history.values()], now, scan, rates);
  const snapshotPath = join(directory, "dashboard.json");
  if (existsSync(snapshotPath)) {
    const previous = JSON.parse(readFileSync(snapshotPath, "utf8"));
    if (JSON.stringify({ ...previous, generatedAt: snapshot.generatedAt }) === JSON.stringify(snapshot)) {
      return previous;
    }
  }
  writeFileSync(snapshotPath, `${JSON.stringify(snapshot)}\n`);
  return snapshot;
}

if (require.main === module) {
  const { env, argv } = process;
  const lookbackDays = Number(env.CI_METRICS_LOOKBACK_DAYS || 7);
  if (!argv[2] || !Number.isInteger(lookbackDays) || lookbackDays < 1 || lookbackDays > 90) {
    throw new Error("A metrics directory and a lookback of 1–90 days are required");
  }
  const api = githubApi(env.GITHUB_REPOSITORY, env.GITHUB_TOKEN);
  const rates = {
    Linux: configuredRate(env.CI_LINUX_USD_PER_MINUTE),
    macOS: configuredRate(env.CI_MACOS_USD_PER_MINUTE),
  };
  collect(api, argv[2], new Date(), lookbackDays, rates).then(snapshot => {
    const { totalRuns, shadowRuns, scan } = snapshot;
    const report = `Collected ${totalRuns} workflow runs (${shadowRuns} shadow) in the reporting window. ` +
      `This scan found ${scan.missingEvidence} missing and ${scan.invalidEvidence} invalid reports.`;
    console.log(report);
    if (env.GITHUB_STEP_SUMMARY) writeFileSync(env.GITHUB_STEP_SUMMARY, `### CI metrics\n\n${report}\n`);
  }).catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}

module.exports = { collect, evidenceFor, githubApi, InvalidEvidence, loadHistory };
