import { readFileSync, readdirSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { randomToken } from "../src/accounts.js";
import { DeviceLoginStore, digest } from "../src/device-login.js";

export function applyMigrations(sql, from = "") {
  const directory = new URL("../migrations/", import.meta.url);
  for (const file of readdirSync(directory).filter(name => name.endsWith(".sql") && name >= from).sort()) {
    sql.exec(readFileSync(new URL(file, directory), "utf8"));
  }
}

export function database(t, { baselineOnly = false } = {}) {
  const sql = new DatabaseSync(":memory:");
  t.after(() => sql.close());
  sql.exec("PRAGMA foreign_keys = ON");
  if (baselineOnly) sql.exec(readFileSync(new URL("../migrations/0001_office_resume.sql", import.meta.url), "utf8"));
  else applyMigrations(sql);
  const prepare = (query, args = []) => {
    const execute = () => {
      const statement = sql.prepare(query);
      return statement.columns().length ? { results: statement.all(...args) } : { results: [], meta: statement.run(...args) };
    };
    return {
      bind: (...values) => prepare(query, values),
      first: async column => {
        const row = sql.prepare(query).get(...args) ?? null;
        return row && column ? row[column] : row;
      },
      all: async () => execute(),
      run: async () => execute(),
      execute,
    };
  };
  const db = { prepare, async batch(statements) {
    sql.exec("BEGIN");
    try {
      const results = statements.map(statement => statement.execute());
      sql.exec("COMMIT");
      return results;
    } catch (error) {
      sql.exec("ROLLBACK");
      throw error;
    }
  } };
  return { db, sql };
}

export async function verifiedSession(store, email) {
  const devices = new DeviceLoginStore(store.d1, store.now);
  const code = randomToken();
  const verifier = randomToken();
  const session = randomToken();
  await devices.put(code, email.trim().toLowerCase(), await digest(verifier));
  await devices.approve(code);
  const account = await devices.exchange(code, verifier, session);
  if (!account) throw new Error("Could not create test session");
  return session;
}
