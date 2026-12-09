import { isDownloadID } from "./downloads.js";

const MAX_REPORT_BYTES = 64 * 1024;
const MAX_EVENTS = 256;
export const LOG_RETENTION_AFTER_RESOLUTION = 7 * 24 * 60 * 60 * 1000;
export const LOG_MAX_AGE = 30 * 24 * 60 * 60 * 1000;
const OFFICE_APPS = ["Word", "Excel", "PowerPoint", "Outlook"];
const VERSION = /^(?:unknown|[0-9.]{1,24})$/;
const UTC_TIMESTAMP = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/;
const OPERATIONS = new Set(["app", "accessibility", "login", "monitoring", "quitOffice", "resumeOffice", "access", "update"]);
const STAGES = new Set(["start", "finish", "permission", "capture", "prepare", "checkpoint", "close", "restore", "refresh", "signIn", "check", "install", "relaunch"]);
const OUTCOMES = new Set(["started", "succeeded", "failed", "granted", "denied"]);
const ERROR_KINDS = new Set(["cocoa", "posix", "network", "system", "office", "other"]);

function hasOnlyFields(value, fields) {
  return value && typeof value === "object" && !Array.isArray(value) && Object.keys(value).every(key => fields.includes(key));
}

const isVersion = value => typeof value === "string" && VERSION.test(value);
const between = (value, min, max) => Number.isInteger(value) && value >= min && value <= max;

function validateEvent(event) {
  if (!hasOnlyFields(event, ["timestamp", "operation", "stage", "outcome", "app", "errorKind", "errorCode", "elapsedMilliseconds", "updateBuilds", "recovery"])) return null;
  const { timestamp, operation, stage, outcome, app, errorKind, errorCode, elapsedMilliseconds, updateBuilds, recovery } = event;
  if (typeof timestamp !== "string" || !UTC_TIMESTAMP.test(timestamp) || !Number.isFinite(Date.parse(timestamp)) ||
      new Date(timestamp).toISOString() !== timestamp || !OPERATIONS.has(operation) || !STAGES.has(stage) || !OUTCOMES.has(outcome)) return null;
  if ((app !== undefined && !OFFICE_APPS.includes(app)) || (errorKind !== undefined && !ERROR_KINDS.has(errorKind))) return null;
  if (errorCode !== undefined && (!errorKind || errorKind === "office" || errorKind === "other" || !between(errorCode, -32768, 32767))) return null;
  if (elapsedMilliseconds !== undefined && !between(elapsedMilliseconds, 0, 86400000)) return null;
  if (updateBuilds !== undefined && (!hasOnlyFields(updateBuilds, ["previous", "target"]) || operation !== "update" ||
      !["install", "relaunch"].includes(stage) || !between(updateBuilds.previous, 1, 9_999_999_999) ||
      !between(updateBuilds.target, updateBuilds.previous + 1, 9_999_999_999))) return null;
  if (stage === "relaunch" && (!updateBuilds || !["succeeded", "failed"].includes(outcome))) return null;
  if (recovery !== undefined && (!hasOnlyFields(recovery, ["dispatch", "confirmation", "layout", "retries", "windows"]) ||
      stage !== "restore" || !app || !["monitoring", "resumeOffice"].includes(operation) ||
      !["succeeded", "failed"].includes(outcome) ||
      ![recovery.dispatch, recovery.confirmation, recovery.layout].every(value => between(value, 0, 86400000)) ||
      !between(recovery.retries, 0, 100000))) return null;
  const windows = recovery?.windows;
  const windowFields = ["opened", "unopened", "recreated", "missing", "placed", "unplaced"];
  if (windows !== undefined && (!hasOnlyFields(windows, windowFields) ||
      !windowFields.every(key => between(windows[key], 0, 100000)))) return null;
  const builds = updateBuilds && { previous: updateBuilds.previous, target: updateBuilds.target };
  const timing = recovery && { dispatch: recovery.dispatch, confirmation: recovery.confirmation, layout: recovery.layout,
    retries: recovery.retries, windows: windows && Object.fromEntries(windowFields.map(key => [key, windows[key]])) };
  return { timestamp, operation, stage, outcome, app, errorKind, errorCode, elapsedMilliseconds, updateBuilds: builds, recovery: timing };
}

function validateReport(report) {
  if (!hasOnlyFields(report, ["format", "appVersion", "appBuild", "macOS", "officeVersions", "events"])) return null;
  const { format, appVersion, appBuild, macOS, officeVersions, events } = report;
  if (format !== 2 || !isVersion(appVersion) || typeof appBuild !== "string" || !/^(?:unknown|[0-9]{1,10})$/.test(appBuild) ||
      !isVersion(macOS) || !hasOnlyFields(officeVersions, OFFICE_APPS) || !Object.values(officeVersions).every(isVersion) ||
      !Array.isArray(events) || events.length > MAX_EVENTS) return null;
  const validated = events.map(validateEvent);
  if (validated.includes(null)) return null;
  const orderedVersions = Object.fromEntries(OFFICE_APPS.filter(name => Object.hasOwn(officeVersions, name)).map(name => [name, officeVersions[name]]));
  return { format, appVersion, appBuild, macOS, officeVersions: orderedVersions, events: validated };
}

async function readReportBody(request) {
  if (Number(request.headers.get("Content-Length")) > MAX_REPORT_BYTES || !request.body) return null;
  const reader = request.body.getReader();
  const buffer = new Uint8Array(MAX_REPORT_BYTES);
  let length = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (length + value.byteLength > MAX_REPORT_BYTES) {
        await reader.cancel();
        return null;
      }
      buffer.set(value, length);
      length += value.byteLength;
    }
    return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(buffer.subarray(0, length)));
  } catch {
    return null;
  } finally {
    reader.releaseLock();
  }
}

export async function receiveIncident(request, { db, accountID, now, json }) {
  const payload = await readReportBody(request);
  if (!hasOnlyFields(payload, ["incidentID", "report"]) || !isDownloadID(payload.incidentID)) {
    return json({ error: "Invalid incident report." }, 400);
  }
  const report = validateReport(payload.report);
  if (!report) return json({ error: "Invalid diagnostic log." }, 400);
  const log = JSON.stringify(report);
  if (new TextEncoder().encode(log).byteLength > MAX_REPORT_BYTES) {
    return json({ error: "Diagnostic log is too large." }, 413);
  }
  const build = report.appBuild === "unknown" ? null : Number(report.appBuild);
  const row = await db.prepare(`INSERT INTO incidents (id, received_at, account_id, app_version, build, log_json, log_expires_at)
    VALUES (?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(id) DO UPDATE SET id = excluded.id
    WHERE incidents.account_id IS excluded.account_id AND incidents.log_json = excluded.log_json
    RETURNING id`).bind(payload.incidentID, now, accountID, report.appVersion, build, log, now + LOG_MAX_AGE).first();
  return row ? json({ incidentID: row.id }, 201) : json({ error: "This incident ID already exists." }, 409);
}

export function incidentText(incident) {
  const report = JSON.parse(incident.log_json);
  const lines = [
    `Office Resume diagnostic report (format ${report.format})`,
    `Incident ${incident.id}`,
    `Received ${new Date(incident.received_at).toISOString()}`,
    `App ${report.appVersion} (build ${report.appBuild})`,
    `macOS ${report.macOS}`,
  ];
  for (const name of OFFICE_APPS) {
    if (Object.hasOwn(report.officeVersions, name)) lines.push(`${name} ${report.officeVersions[name]}`);
  }
  lines.push("");
  if (report.events.length === 0) lines.push("No diagnostic events in the last 24 hours.");
  for (const event of report.events) {
    const { timestamp, operation, stage, outcome, app, errorKind, errorCode, elapsedMilliseconds, updateBuilds, recovery } = event;
    const fields = [timestamp, operation, stage, outcome, app, errorKind];
    if (errorCode !== undefined) fields.push(`code=${errorCode}`);
    if (elapsedMilliseconds !== undefined) fields.push(`${elapsedMilliseconds}ms`);
    if (updateBuilds) fields.push(`build ${updateBuilds.previous} → ${updateBuilds.target}`);
    if (recovery) fields.push(`dispatch ${recovery.dispatch}ms, confirmation ${recovery.confirmation}ms, layout ${recovery.layout}ms, retries ${recovery.retries}`);
    if (recovery?.windows) {
      const { opened, unopened, recreated, missing, placed, unplaced } = recovery.windows;
      fields.push(`files opened ${opened}, unopened ${unopened}`, `windows recreated ${recreated}, missing ${missing}, placed ${placed}, unplaced ${unplaced}`);
    }
    lines.push(fields.filter(field => field !== undefined).join(" · "));
  }
  return lines.join("\n") + "\n";
}

export async function expireIncidentLogs(db, now = Date.now()) {
  await db.prepare(`UPDATE incidents SET log_json = NULL WHERE id IN (
    SELECT id FROM incidents WHERE log_json IS NOT NULL AND log_expires_at <= ? ORDER BY log_expires_at LIMIT 100
  )`).bind(now).run();
}
