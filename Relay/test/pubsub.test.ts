import { env } from "cloudflare:test";
import { beforeEach, describe, expect, it } from "vitest";
import { FakeServices } from "./fakes";

const personal = "person@example.com";
const work = "worker@example.org";
const phone = "a".repeat(64);

let fake: FakeServices;

beforeEach(async () => {
  fake = await FakeServices.create();
  await fake.connect(personal, 100, 3);
  await fake.connect(work, 500, 2);
  await fake.addDevice(phone);
});

describe("JWT checks", () => {
  it("accepts a good token and fetches Google's keys once while cached", async () => {
    const relay = fake.relay();
    expect((await relay.handle(await fake.notice(personal, 100), fake.env())).status).toBe(204);
    expect((await relay.handle(await fake.notice(personal, 100), fake.env())).status).toBe(204);
    expect(fake.certsFetches).toBe(1);
  });

  it.each([
    ["expired", { exp: Math.floor(Date.parse("2026-12-14T00:00:00Z") / 1000) }],
    ["wrong audience", { aud: "https://other.example.com/pubsub" }],
    ["wrong service account", { email: "someone@example.iam.gserviceaccount.com" }],
    ["unverified email", { email_verified: false }],
    ["wrong issuer", { iss: "https://evil.example.com" }],
  ])("refuses a token with %s", async (_, claims) => {
    const response = await fake.relay().handle(await fake.notice(personal, 110, await fake.jwt(claims)), fake.env());
    expect(response.status).toBe(401);
    expect(fake.gmailCalls()).toEqual([]);
  });

  it("refuses a bad signature", async () => {
    const good = await fake.jwt();
    const [h, p] = good.split(".");
    const other = (await fake.jwt({ sub: "other" })).split(".")[2];
    const response = await fake.relay().handle(await fake.notice(personal, 110, `${h}.${p}.${other}`), fake.env());
    expect(response.status).toBe(401);
  });

  it("refuses an unknown key id and a missing header", async () => {
    const relay = fake.relay();
    expect((await relay.handle(await fake.notice(personal, 110, await fake.jwt({}, "nope")), fake.env())).status).toBe(401);
    const request = await fake.notice(personal, 110);
    request.headers.delete("authorization");
    expect((await relay.handle(request, fake.env())).status).toBe(401);
  });
});

describe("badge pushes", () => {
  it("sends the new unified count when an account's Inbox count changes", async () => {
    const historyId = fake.change(personal, 1);
    const response = await fake.relay().handle(await fake.notice(personal, historyId), fake.env());
    expect(response.status).toBe(204);
    expect(fake.apns).toHaveLength(1);
    expect(fake.apns[0].payload).toEqual({ aps: { badge: 3 } });
    expect(fake.apns[0].host).toBe("api.sandbox.push.apple.com");
    expect(fake.apns[0].headers["apns-push-type"]).toBe("alert");
    expect(fake.apns[0].headers["apns-priority"]).toBe("10");
    expect(fake.apns[0].headers["apns-topic"]).toBe("com.example.letterbox");
    const row = await env.DB.prepare("SELECT history_id, inbox_unread FROM accounts WHERE email = ?").bind(personal).first();
    expect(row).toEqual({ history_id: String(historyId), inbox_unread: 1 });
  });

  it("sends to every device on its own APNs host", async () => {
    await fake.addDevice("b".repeat(64), "production");
    await fake.relay().handle(await fake.notice(work, fake.change(work, 5)), fake.env());
    expect(fake.apns.map((a) => a.host).sort()).toEqual(["api.push.apple.com", "api.sandbox.push.apple.com"]);
    expect(fake.apns.every((a) => a.payload.aps.badge === 8)).toBe(true);
  });

  it("sends nothing when the count is unchanged", async () => {
    const historyId = fake.change(personal, 3, [{ id: "m1", labelIds: ["SENT"] }]);
    await fake.relay().handle(await fake.notice(personal, historyId), fake.env());
    expect(fake.apns).toEqual([]);
  });

  it("handles a notice only once", async () => {
    const relay = fake.relay();
    const historyId = fake.change(personal, 4);
    await relay.handle(await fake.notice(personal, historyId), fake.env());
    await relay.handle(await fake.notice(personal, historyId), fake.env());
    expect(fake.apns).toHaveLength(1);
  });

  it("acknowledges an unknown account without calling Gmail", async () => {
    const response = await fake.relay().handle(await fake.notice("stranger@example.net", 999), fake.env());
    expect(response.status).toBe(204);
    expect(fake.gmailCalls()).toEqual([]);
  });

  it("restarts from the profile when the history id has expired", async () => {
    fake.expireHistory(personal);
    const historyId = fake.change(personal, 7, [{ id: "m1", labelIds: ["INBOX", "UNREAD"] }]);
    await fake.relay().handle(await fake.notice(personal, historyId), fake.env({ ALERTS: "on" }));
    expect(fake.apns.map((a) => a.payload)).toEqual([{ aps: { badge: 9 } }]);
    const row = await env.DB.prepare("SELECT history_id FROM accounts WHERE email = ?").bind(personal).first();
    expect(row).toEqual({ history_id: String(historyId) });
  });

  it("deletes devices APNs says are gone", async () => {
    const gone = "c".repeat(64);
    const bad = "d".repeat(64);
    await fake.addDevice(gone);
    await fake.addDevice(bad);
    fake.apnsStatus.set(gone, { status: 410, reason: "Unregistered" });
    fake.apnsStatus.set(bad, { status: 400, reason: "BadDeviceToken" });
    await fake.relay().handle(await fake.notice(personal, fake.change(personal, 0)), fake.env());
    const { results } = await env.DB.prepare("SELECT token FROM devices").all();
    expect(results).toEqual([{ token: phone }]);
  });

  it("asks Pub/Sub to retry when Gmail fails", async () => {
    fake.mailboxes.delete(personal);
    const response = await fake.relay().handle(await fake.notice(personal, 200), fake.env());
    expect(response.status).toBe(503);
    expect(fake.apns).toEqual([]);
  });

  it("acknowledges malformed notices", async () => {
    const request = new Request("https://relay.example.com/pubsub", {
      method: "POST",
      headers: { authorization: `Bearer ${await fake.jwt()}` },
      body: JSON.stringify({ message: { data: "not base64 json" } }),
    });
    expect((await fake.relay().handle(request, fake.env())).status).toBe(204);
  });
});

describe("alerts", () => {
  it("sends an alert for each new unread Inbox message with the badge", async () => {
    const historyId = fake.change(personal, 5, [
      { id: "new1", labelIds: ["INBOX", "UNREAD", "CATEGORY_PERSONAL"] },
      { id: "read", labelIds: ["INBOX"] },
      { id: "sent", labelIds: ["INBOX", "UNREAD", "SENT"] },
      { id: "archived", labelIds: ["UNREAD", "Label_1"] },
      { id: "new2", labelIds: ["INBOX", "UNREAD"] },
    ]);
    await fake.relay().handle(await fake.notice(personal, historyId), fake.env({ ALERTS: "on" }));
    expect(fake.apns.map((a) => a.payload)).toEqual([
      { aps: { alert: { title: "New Mail" }, badge: 7, sound: "default", "mutable-content": 1 }, account: personal, messageId: "new1" },
      { aps: { alert: { title: "New Mail" }, badge: 7, sound: "default", "mutable-content": 1 }, account: personal, messageId: "new2" },
    ]);
  });

  it("sends only a badge push while alerts are off", async () => {
    const historyId = fake.change(personal, 4, [{ id: "new1", labelIds: ["INBOX", "UNREAD"] }]);
    await fake.relay().handle(await fake.notice(personal, historyId), fake.env());
    expect(fake.apns.map((a) => a.payload)).toEqual([{ aps: { badge: 6 } }]);
  });
});
