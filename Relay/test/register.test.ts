import { env } from "cloudflare:test";
import { beforeEach, describe, expect, it } from "vitest";
import { FakeServices } from "./fakes";
import { decryptToken } from "../src/tokens";

let fake: FakeServices;

beforeEach(async () => {
  fake = await FakeServices.create();
});

function register(body: unknown, secret = "test-register-secret"): Request {
  return new Request("https://relay.example.com/register", {
    method: "POST",
    headers: { authorization: `Bearer ${secret}`, "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

describe("/register", () => {
  it("refuses a wrong or missing secret", async () => {
    const relay = fake.relay();
    expect((await relay.handle(register({ token: "a".repeat(64), environment: "sandbox" }, "wrong"), fake.env())).status).toBe(401);
    const missing = register({ token: "a".repeat(64), environment: "sandbox" });
    missing.headers.delete("authorization");
    expect((await relay.handle(missing, fake.env())).status).toBe(401);
    expect((await env.DB.prepare("SELECT COUNT(*) AS n FROM devices").first())?.n).toBe(0);
  });

  it("stores the device and answers with the unified count", async () => {
    await fake.connect("person@example.com", 100, 3);
    await fake.connect("worker@example.org", 200, 4);
    const response = await fake.relay().handle(register({ token: "AB".repeat(32), environment: "production" }), fake.env());
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ badge: 7 });
    const { results } = await env.DB.prepare("SELECT token, environment FROM devices").all();
    expect(results).toEqual([{ token: "ab".repeat(32), environment: "production" }]);
  });

  it("refuses a bad environment or token", async () => {
    const relay = fake.relay();
    expect((await relay.handle(register({ token: "a".repeat(64), environment: "staging" }), fake.env())).status).toBe(400);
    expect((await relay.handle(register({ token: "not hex", environment: "sandbox" }), fake.env())).status).toBe(400);
  });
});

describe("sign-in", () => {
  function start(secret: string): Request {
    return new Request("https://relay.example.com/auth/start", { method: "POST", body: new URLSearchParams({ secret }) });
  }

  it("refuses a wrong secret", async () => {
    const response = await fake.relay().handle(start("wrong"), fake.env());
    expect(response.status).toBe(403);
    expect(response.headers.get("location")).toBeNull();
  });

  it("redirects to Google with the metadata scope and offline access", async () => {
    const response = await fake.relay().handle(start("test-register-secret"), fake.env());
    expect(response.status).toBe(303);
    const location = new URL(response.headers.get("location")!);
    expect(location.origin + location.pathname).toBe("https://accounts.google.com/o/oauth2/v2/auth");
    expect(location.searchParams.get("scope")).toBe("https://www.googleapis.com/auth/gmail.metadata");
    expect(location.searchParams.get("access_type")).toBe("offline");
    expect(location.searchParams.get("redirect_uri")).toBe("https://relay.example.com/auth/callback");
    expect(response.headers.get("set-cookie")).toContain(`relay_state=${location.searchParams.get("state")};`);
  });

  it("refuses a callback whose state doesn't match", async () => {
    const request = new Request("https://relay.example.com/auth/callback?code=c1&state=abc", { headers: { cookie: "relay_state=xyz" } });
    expect((await fake.relay().handle(request, fake.env())).status).toBe(400);
  });

  it("stores the account with an encrypted refresh token and the profile's history id", async () => {
    fake.mailboxes.set("person@example.com", { historyId: 4321, inboxUnread: 6, added: [] });
    fake.codes.set("c1", { email: "person@example.com", refreshToken: "refresh-secret" });
    const request = new Request("https://relay.example.com/auth/callback?code=c1&state=s1", { headers: { cookie: "relay_state=s1" } });
    const response = await fake.relay().handle(request, fake.env());
    expect(response.status).toBe(200);
    const row = await env.DB.prepare("SELECT * FROM accounts").first<Record<string, any>>();
    expect(row?.email).toBe("person@example.com");
    expect(row?.history_id).toBe("4321");
    expect(row?.inbox_unread).toBe(6);
    expect(row?.refresh_token).not.toContain("refresh-secret");
    expect(await decryptToken(row!.refresh_token, "person@example.com", env.TOKEN_KEY)).toBe("refresh-secret");
  });
});
