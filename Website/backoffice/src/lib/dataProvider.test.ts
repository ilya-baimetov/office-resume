import { describe, expect, it, vi } from "vitest";
import { createDataProvider } from "./dataProvider";

describe("Office Resume data provider", () => {
  it("reads every cursor page, filters and sorts records, and paginates locally", async () => {
    const fetcher = vi.fn<typeof fetch>()
      .mockResolvedValueOnce(Response.json({ records: [{ id: "a", email: "alan@example.test", complimentary_enabled: 1 }], next: "a" }))
      .mockResolvedValueOnce(Response.json({ records: [{ id: "b", email: "beck@example.test", complimentary_enabled: 1 },
        { id: "c", email: "chris@example.test", complimentary_enabled: 0 }], next: null }));
    const provider = createDataProvider(fetcher);
    const result = await provider.getList("accounts", {
      pagination: { page: 1, perPage: 1 }, sort: { field: "email", order: "DESC" },
      filter: { q: "@EXAMPLE.TEST", complimentary_enabled: 1 },
    });
    expect(result).toMatchObject({ total: 2, data: [{ id: "b" }] });
    expect(fetcher.mock.calls.map(([path]) => path)).toEqual([
      "/backoffice/v1/accounts?after=&limit=90", "/backoffice/v1/accounts?after=a&limit=90",
    ]);
  });

  it("sends guarded commands with an idempotency key and preserves conflict details", async () => {
    const detail = { title: "The data changed since you read it", status: 409,
      current: [{ table: "accounts", record: { complimentary_version: 5 } }] };
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(Response.json(detail,
      { status: 409, headers: { "Content-Type": "application/problem+json" } }));
    const provider = createDataProvider(fetcher);
    const command = { type: "complimentary.revoke", args: { email: "reader@example.test" }, expect: { complimentary_version: 4 } };
    await expect(provider.command([command], "retry-key")).rejects.toMatchObject({ status: 409, body: detail });
    expect(fetcher).toHaveBeenCalledWith("/backoffice/v1/commands", {
      method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json", "Idempotency-Key": "retry-key" },
      body: JSON.stringify({ commands: [command] }),
    });
  });
});
