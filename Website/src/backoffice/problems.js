export class Problem extends Error {
  constructor(status, code, title, details = {}) {
    super(title);
    this.status = status;
    this.code = code;
    this.details = details;
  }

  response() {
    return Response.json({
      type: "/backoffice/v1/problems/" + this.code, title: this.message, status: this.status, ...this.details,
    }, { status: this.status, headers: { "Content-Type": "application/problem+json", "Cache-Control": "no-store" } });
  }
}

export function invalid(field, message) {
  return new Problem(422, "invalid-request", "Request validation failed", { errors: [{ field, message }] });
}
