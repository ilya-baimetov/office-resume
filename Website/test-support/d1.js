import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";

export function database(t) {
  const sql = new DatabaseSync(":memory:");
  t.after(() => sql.close());
  sql.exec("PRAGMA foreign_keys = ON");
  sql.exec(readFileSync(new URL("../migrations/0001_office_resume.sql", import.meta.url), "utf8"));
  const prepare = (query, args = []) => {
    const execute = () => {
      const statement = sql.prepare(query);
      return statement.columns().length ? { results: statement.all(...args) } : { results: [], meta: statement.run(...args) };
    };
    return {
      bind: (...values) => prepare(query, values),
      first: async () => sql.prepare(query).get(...args) ?? null,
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
  const code = await store.createMagicLink(email);
  return (await store.exchangeMagicLink(code)).sessionToken;
}
