export function logFailure(operation, error, details = {}) {
  const status = Number.isInteger(error?.status) && error.status >= 400 && error.status <= 599
    ? error.status : undefined;
  const kind = status ? "upstream_http"
    : ["TimeoutError", "AbortError", "TypeError"].includes(error?.name) ? error.name : "operation_failed";
  console.error({ event: "operation_failed", operation, kind, ...(status && { status }), ...details });
}

export function logBacklog(operation, dueAt, now) {
  if (dueAt != null && now - dueAt >= 10 * 60_000) {
    console.warn({ event: "job_backlog", operation, overdueSeconds: Math.floor((now - dueAt) / 1000) });
  }
}

export async function logAdminAction(db, operation, actor, target, outcome, details = {}) {
  console.info({ event: "admin_action", operation, actor, target, outcome, ...details });
  try {
    await db.prepare(`INSERT INTO admin_audit_log
      (recorded_at, operation, actor, target, outcome, details_json) VALUES (?, ?, ?, ?, ?, ?)`)
      .bind(Date.now(), operation, actor, target, outcome, JSON.stringify(details)).run();
  } catch (error) {
    logFailure("admin.audit", error);
  }
}
