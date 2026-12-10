import { LOG_MAX_AGE, LOG_RETENTION_AFTER_RESOLUTION } from "../incidents.js";
import { ADMIN_SESSION_SQL } from "../admin-session.js";
import { digest } from "../request-limits.js";
import { invalid, Problem } from "./problems.js";
import { record } from "./records.js";

const text = { type: "string", minLength: 1, maxLength: 128 };
const email = { type: "string", minLength: 3, maxLength: 254, format: "email" };
const integer = { type: "integer", minimum: 0 };
const time = { type: ["integer", "null"], minimum: 0 };
export const commandDefinitions = {
  "complimentary.grant": {
    summary: "Grant perpetual complimentary access", args: { email },
    expect: { complimentary_enabled: { ...integer, maximum: 1 }, complimentary_version: integer },
  },
  "complimentary.revoke": {
    summary: "Revoke complimentary access", args: { email },
    expect: { complimentary_enabled: { ...integer, maximum: 1 }, complimentary_version: integer },
  },
  "sessions.revoke_all": {
    summary: "Sign the account out of all Mac app sessions", args: { account_id: text },
    expect: { email, email_verified_at: time },
  },
  "incidents.resolve": {
    summary: "Resolve an incident and shorten log retention", args: { id: text }, expect: { resolved_at: time },
  },
};
export const maxCommands = 25;

function object(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function validateProperties(input, specs, prefix, required) {
  if (!object(input)) throw invalid(prefix, "Expected an object.");
  for (const key of Object.keys(input)) {
    if (!Object.hasOwn(specs, key)) throw invalid(prefix + "." + key, "Unsupported property.");
  }
  return Object.fromEntries(Object.entries(specs).flatMap(([name, spec]) => {
    if (!required && !Object.hasOwn(input, name)) return [];
    const value = typeof input[name] === "string" && spec.format === "email" ? input[name].trim().toLowerCase() : input[name];
    const accepted = [spec.type].flat();
    const valid = (value === null && accepted.includes("null")) ||
      (accepted.includes("integer") && Number.isSafeInteger(value) && value >= spec.minimum && value <= (spec.maximum ?? Infinity)) ||
      (accepted.includes("string") && typeof value === "string" && value.length >= spec.minLength && value.length <= spec.maxLength &&
        (spec.format !== "email" || /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value)));
    if (!valid) throw invalid(prefix + "." + name, "Invalid value.");
    return [[name, value]];
  }));
}

function validate(input) {
  if (!Array.isArray(input) || !input.length || input.length > maxCommands) {
    throw invalid("commands", `Provide between 1 and ${maxCommands} commands.`);
  }
  return input.map((command, index) => {
    const prefix = `commands.${index}`;
    if (!object(command) || !Object.hasOwn(commandDefinitions, command.type) ||
        Object.keys(command).some(key => !["type", "args", "expect"].includes(key))) {
      throw invalid(prefix, "Unknown command or property.");
    }
    const def = commandDefinitions[command.type];
    return { type: command.type, args: validateProperties(command.args, def.args, prefix + ".args", true),
      expect: command.expect === undefined ? {} : validateProperties(command.expect, def.expect, prefix + ".expect", false) };
  });
}

function plan(db, { type, args, expect }, now) {
  const roster = type.startsWith("complimentary.");
  const incident = type === "incidents.resolve";
  const table = incident ? "incidents" : "accounts";
  const key = roster ? "email" : "id";
  const value = roster ? args.email : args.id ?? args.account_id;
  const tests = Object.entries(expect);
  const tableLookup = `SELECT id FROM ${table} WHERE ${key} = ?`;
  const conditions = tests.map(([column]) => `${column} IS ?`).join(" AND ");
  const guard = tests.length
    ? { cond: `EXISTS (SELECT 1 FROM ${table} WHERE ${key} = ? AND ${conditions})`, bindings: [value, ...tests.map(([, expected]) => expected)] }
    : !roster ? { cond: `EXISTS (${tableLookup})`, bindings: [value] } : null;
  const target = () => db.prepare(tableLookup).bind(value).first("id");

  let write;
  if (type === "complimentary.grant") {
    write = db.prepare(`INSERT INTO accounts (email, created_at, complimentary_enabled, complimentary_version)
      VALUES (?, ?, 1, 1) ON CONFLICT(email) DO UPDATE SET complimentary_enabled = 1,
      complimentary_version = accounts.complimentary_version + 1 WHERE accounts.complimentary_enabled = 0`).bind(value, now);
  } else if (type === "complimentary.revoke") {
    write = db.prepare(`UPDATE accounts SET complimentary_enabled = 0, complimentary_version = complimentary_version + 1
      WHERE email = ? AND complimentary_enabled = 1`).bind(value);
  } else if (incident) {
    write = db.prepare(`UPDATE incidents SET resolved_at = ?1, log_expires_at = MIN(
      COALESCE(log_expires_at, received_at + ?2), ?3) WHERE id = ?4 AND resolved_at IS NULL`)
      .bind(now, LOG_MAX_AGE, now + LOG_RETENTION_AFTER_RESOLUTION, value);
  } else {
    write = db.prepare("DELETE FROM sessions WHERE kind = 'app' AND account_id = ?").bind(value);
  }
  return { type, table, target, tableLookup, value, write, guard };
}

const guardStatement = (db, label, { cond, bindings }) => db.prepare(
  `INSERT INTO guard (ok, label) SELECT 0, ? WHERE NOT COALESCE((${cond}), 0)`,
).bind(label, ...bindings);

async function conflict(db, plans, now) {
  const failed = [];
  const current = [];
  for (const [index, p] of plans.entries()) {
    if (!p.guard) continue;
    const ok = await db.prepare(`SELECT (${p.guard.cond}) AS ok`).bind(...p.guard.bindings).first("ok");
    if (ok) continue;
    failed.push(`commands.${index}`);
    const id = await p.target();
    current.push({ table: p.table, record: id ? await record(db, p.table, id, now) : null });
  }
  return new Problem(409, "conflict", "The data changed since you read it", { failed, current });
}

function replay(prior, hash) {
  if (prior.request_hash !== hash) throw new Problem(409, "idempotency-conflict", "Idempotency-Key already used for another request");
  return { results: JSON.parse(prior.response) };
}

export async function executeCommands({ db, actor, now, adminId, sessionHash }, input, key) {
  const commands = validate(input);
  const plans = commands.map(command => plan(db, command, now));
  const hash = key && await digest(JSON.stringify(commands));
  const existing = () => db.prepare("SELECT request_hash, response FROM admin_command_requests WHERE account_id = ? AND key = ?")
    .bind(adminId, key).first();
  if (key) {
    const prior = await existing();
    if (prior) return replay(prior, hash);
  }

  const statements = [];
  if (key) {
    statements.push(guardStatement(db, "admin session", {
      cond: `EXISTS (SELECT 1 FROM (${ADMIN_SESSION_SQL}) WHERE id = ?)`, bindings: [sessionHash, now, adminId],
    }), db.prepare("INSERT INTO admin_command_requests (account_id, key, request_hash, created_at) VALUES (?, ?, ?, ?)")
      .bind(adminId, key, hash, now));
  }
  for (const [index, p] of plans.entries()) {
    if (p.guard) statements.push(guardStatement(db, `commands.${index}`, p.guard));
  }
  const auditIndexes = [];
  for (const p of plans) {
    statements.push(p.write);
    auditIndexes.push(statements.length);
    const details = p.type === "sessions.revoke_all"
      ? (adminId ? "json_object('count', changes(), 'admin_id', ?)" : "json_object('count', changes())")
      : (adminId ? "json_object('admin_id', ?)" : "'{}'");
    statements.push(db.prepare(`INSERT INTO admin_audit_log (recorded_at, operation, actor, target, outcome, details_json)
      SELECT ?, ?, ?, (${p.tableLookup}), CASE WHEN changes() > 0 THEN 'applied' ELSE 'no_change' END, ${details}
      RETURNING operation, actor, target, outcome, details_json`).bind(now, p.type, actor, p.value, ...(adminId ? [adminId] : [])));
    if (key) {
      statements.push(db.prepare(`UPDATE admin_command_requests SET response = json_insert(response, '$[#]', json((
        SELECT json_object('type', operation, 'ok', json('true'), 'id', target, 'outcome', outcome,
          'details', json(details_json)) FROM admin_audit_log WHERE id = last_insert_rowid())))
        WHERE account_id = ? AND key = ?`).bind(adminId, key));
    }
  }

  let results;
  try {
    results = await db.batch(statements);
  } catch (error) {
    const message = String(error?.message ?? "");
    if (key && /UNIQUE constraint failed: admin_command_requests/i.test(message)) {
      const prior = await existing();
      if (prior) return replay(prior, hash);
    }
    if (/CHECK constraint failed: (?:command_guard|ok\s*=\s*1)/i.test(message)) {
      if (key && !await db.prepare(ADMIN_SESSION_SQL).bind(sessionHash, now).first()) {
        throw new Problem(401, "authentication", "Admin sign-in required");
      }
      throw await conflict(db, plans, now);
    }
    if (/constraint failed/i.test(message)) throw new Problem(422, "constraint", "Rejected by a database rule");
    throw error;
  }
  return { results: auditIndexes.map(index => {
    const row = results[index].results[0];
    const details = JSON.parse(row.details_json);
    console.info({ event: "admin_action", operation: row.operation, actor: row.actor, target: row.target, outcome: row.outcome, ...details });
    return { type: row.operation, ok: true, id: row.target, outcome: row.outcome, details };
  }) };
}
