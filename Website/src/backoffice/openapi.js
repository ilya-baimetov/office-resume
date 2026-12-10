import { commandDefinitions, maxCommands } from "./commands.js";
import { tables } from "./records.js";

const object = (properties, required = Object.keys(properties)) => ({ type: "object", properties, required, additionalProperties: false });
const string = { type: "string" };
const limit = { type: "integer", minimum: 1, maximum: 90, default: 50 };
const parameter = (name, schema, where = "query", required = false) => ({ name, in: where, schema, required });
const response = (description, schema = {}) => ({ description, content: { "application/json": { schema } } });
const problem = { description: "Problem details", content: { "application/problem+json": { schema: { $ref: "#/components/schemas/Problem" } } } };
const secured = (summary, scope, options = {}) => ({
  summary, security: [{ bearer: [] }], "x-token-scope": scope, ...options,
});
const body = schema => ({ required: true, content: { "application/json": { schema } } });

export function openapi() {
  const command = { oneOf: Object.entries(commandDefinitions).map(([name, def]) => ({
    title: def.summary,
    ...object({ type: { const: name }, args: object(def.args), expect: object(def.expect, []) }, ["type", "args"]),
  })) };
  return {
    openapi: "3.1.0", info: { title: "Office Resume Back Office", version: "1.0.0" },
    servers: [{ url: "/backoffice/v1" }],
    paths: {
      "/openapi.json": { get: { summary: "API contract", responses: { "200": response("OpenAPI 3.1 document") } } },
      "/changes": { get: secured("Read a snapshot followed by changes", "read", {
        parameters: [parameter("since", string), parameter("tables", { type: "string", description: "Comma-separated tables" }), parameter("limit", limit)],
        responses: { "200": response("Cursor page"), "410": problem, default: problem },
      }) },
      "/lease": {
        post: secured("Acquire the token's 120-second sync lease", "read", { responses: { "200": response("Lease and saved state"), default: problem } }),
        delete: secured("Checkpoint and release the lease", "read", { requestBody: body(object({ lease: string, state: { type: "object" } })),
          responses: { "204": { description: "Lease released" }, default: problem } }),
      },
      "/commands": { post: secured("Execute all commands atomically", "write", {
        parameters: [parameter("Idempotency-Key", { type: "string", minLength: 1, maxLength: 200, pattern: "^[!-~]+$" }, "header", true)],
        requestBody: body(object({ commands: { type: "array", minItems: 1, maxItems: maxCommands, items: command } })),
        responses: { "200": response("Command results"), "409": problem, "422": problem, default: problem },
      }) },
      ...Object.fromEntries(tables.flatMap(table => [
        ["/" + table, { get: secured("List " + table, "read", {
          parameters: [parameter("after", string), parameter("limit", limit), ...(table === "accounts" ? [parameter("email", { ...string, format: "email" })] : [])], responses: { "200": response("Record page"), default: problem },
        }) }],
        ["/" + table + "/{id}", { get: secured("Get a record from " + table, "read", {
          parameters: [parameter("id", { ...string, maxLength: 180 }, "path", true)], responses: { "200": response("Record"), default: problem },
        }) }],
      ])),
    },
    components: {
      securitySchemes: { bearer: { type: "http", scheme: "bearer" } },
      schemas: { Problem: { type: "object", properties: { type: string, title: string, status: { type: "integer" },
        detail: string, errors: { type: "array" }, failed: { type: "array" }, current: { type: "array" } },
      required: ["type", "title", "status"] } },
    },
  };
}
