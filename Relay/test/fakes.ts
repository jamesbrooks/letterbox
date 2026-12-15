import { env } from "cloudflare:test";
import { base64url, base64urlJSON, bytesToBase64 } from "../src/encoding";
import { Relay } from "../src/relay";
import { encryptToken } from "../src/tokens";

export const pushAccount = "push@letterbox-relay.iam.gserviceaccount.com";
export const audience = "https://relay.example.com/pubsub";

export interface FakeMessage {
  id: string;
  labelIds: string[];
}

interface FakeMailbox {
  historyId: number;
  inboxUnread: number;
  added: { historyId: number; message: FakeMessage }[];
  historyExpired?: boolean;
}

export interface ApnsRequest {
  host: string;
  token: string;
  headers: Record<string, string>;
  payload: any;
}

/** Plays Google OAuth, Gmail, Google's JWKS and APNs for the relay. */
export class FakeServices {
  mailboxes = new Map<string, FakeMailbox>();
  refreshTokens = new Map<string, string>();
  codes = new Map<string, { email: string; refreshToken?: string }>();
  apnsStatus = new Map<string, { status: number; reason?: string }>();
  apns: ApnsRequest[] = [];
  requests: string[] = [];
  certsFetches = 0;
  now = Date.parse("2026-12-15T00:00:00Z");
  private signingKey!: CryptoKey;
  private jwks: JsonWebKey[] = [];

  static async create(): Promise<FakeServices> {
    const fake = new FakeServices();
    const pair = (await crypto.subtle.generateKey(
      { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
      true,
      ["sign", "verify"],
    )) as CryptoKeyPair;
    fake.signingKey = pair.privateKey;
    const jwk = (await crypto.subtle.exportKey("jwk", pair.publicKey)) as JsonWebKey;
    fake.jwks = [{ ...jwk, kid: "k1", use: "sig", alg: "RS256" } as JsonWebKey];
    return fake;
  }

  relay(): Relay {
    return new Relay({ fetch: (input, init) => this.fetch(input, init), now: () => this.now });
  }

  env(overrides: Partial<typeof env> = {}): typeof env {
    return {
      ...env,
      GOOGLE_CLIENT_ID: "client.example.com",
      PUBSUB_AUDIENCE: audience,
      PUBSUB_SERVICE_ACCOUNT: pushAccount,
      APNS_TEAM_ID: "TEAM123456",
      APNS_KEY_ID: "KEY1234567",
      APNS_TOPIC: "com.example.letterbox",
      ALERTS: "off",
      ...overrides,
    };
  }

  /** Adds a mailbox to the fake Gmail and a connected account row to D1. */
  async connect(email: string, historyId: number, inboxUnread: number): Promise<void> {
    this.mailboxes.set(email, { historyId, inboxUnread, added: [] });
    this.refreshTokens.set(`refresh-${email}`, email);
    await env.DB.prepare("INSERT INTO accounts (email, refresh_token, history_id, inbox_unread, updated_at) VALUES (?, ?, ?, ?, 0)")
      .bind(email, await encryptToken(`refresh-${email}`, email, env.TOKEN_KEY), String(historyId), inboxUnread)
      .run();
  }

  async addDevice(token: string, environment = "sandbox"): Promise<void> {
    await env.DB.prepare("INSERT INTO devices (token, environment, updated_at) VALUES (?, ?, 0)").bind(token, environment).run();
  }

  /** A change in the mailbox: a new history id, a new Inbox count and any added messages. */
  change(email: string, inboxUnread: number, added: FakeMessage[] = []): number {
    const box = this.mailboxes.get(email)!;
    box.historyId += 10;
    box.inboxUnread = inboxUnread;
    for (const message of added) box.added.push({ historyId: box.historyId, message });
    return box.historyId;
  }

  expireHistory(email: string): void {
    this.mailboxes.get(email)!.historyExpired = true;
  }

  async jwt(claims: Record<string, unknown> = {}, kid = "k1"): Promise<string> {
    const nowSeconds = Math.floor(this.now / 1000);
    const unsigned = `${base64urlJSON({ alg: "RS256", kid, typ: "JWT" })}.${base64urlJSON({
      iss: "https://accounts.google.com",
      aud: audience,
      email: pushAccount,
      email_verified: true,
      iat: nowSeconds,
      exp: nowSeconds + 3600,
      sub: "1234",
      ...claims,
    })}`;
    const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", this.signingKey, new TextEncoder().encode(unsigned));
    return `${unsigned}.${base64url(sig)}`;
  }

  async notice(email: string, historyId: number | string, jwt?: string): Promise<Request> {
    const data = bytesToBase64(new TextEncoder().encode(JSON.stringify({ emailAddress: email, historyId })));
    return new Request("https://relay.example.com/pubsub", {
      method: "POST",
      headers: { authorization: `Bearer ${jwt ?? (await this.jwt())}`, "content-type": "application/json" },
      body: JSON.stringify({ message: { data, messageId: "1" }, subscription: "projects/example/subscriptions/relay" }),
    });
  }

  gmailCalls(): string[] {
    return this.requests.filter((r) => r.includes("gmail.googleapis.com"));
  }

  private async fetch(input: RequestInfo | URL, init?: RequestInit): Promise<Response> {
    const request = new Request(input, init);
    const url = new URL(request.url);
    this.requests.push(`${request.method} ${url.origin}${url.pathname}`);

    if (url.href === "https://www.googleapis.com/oauth2/v3/certs") {
      this.certsFetches++;
      return Response.json({ keys: this.jwks }, { headers: { "cache-control": "public, max-age=3600" } });
    }
    if (url.href === "https://oauth2.googleapis.com/token") return this.token(await request.formData());
    if (url.host === "gmail.googleapis.com") return this.gmail(request, url);
    if (url.host.endsWith("push.apple.com")) {
      const token = url.pathname.split("/").pop()!;
      this.apns.push({ host: url.host, token, headers: Object.fromEntries(request.headers), payload: await request.json() });
      const result = this.apnsStatus.get(token) ?? { status: 200 };
      return result.status === 200 ? new Response(null, { status: 200 }) : Response.json({ reason: result.reason }, { status: result.status });
    }
    return new Response("unexpected request", { status: 599 });
  }

  private token(form: FormData): Response {
    if (form.get("client_secret") !== "test-client-secret") return Response.json({ error: "invalid_client" }, { status: 401 });
    let email: string | undefined;
    let refreshToken: string | undefined;
    if (form.get("grant_type") === "authorization_code") {
      const code = this.codes.get(String(form.get("code")));
      email = code?.email;
      refreshToken = code?.refreshToken;
    } else {
      email = this.refreshTokens.get(String(form.get("refresh_token")));
    }
    if (!email) return Response.json({ error: "invalid_grant" }, { status: 400 });
    return Response.json({ access_token: `access-${email}`, expires_in: 3599, ...(refreshToken ? { refresh_token: refreshToken } : {}) });
  }

  private gmail(request: Request, url: URL): Response {
    const email = request.headers.get("authorization")?.replace("Bearer access-", "");
    const box = email ? this.mailboxes.get(email) : undefined;
    if (!email || !box) return new Response("unauthorized", { status: 401 });
    const path = url.pathname.replace("/gmail/v1/users/me", "");
    if (path === "/profile") return Response.json({ emailAddress: email, historyId: String(box.historyId) });
    if (path === "/labels/INBOX") return Response.json({ id: "INBOX", threadsUnread: box.inboxUnread });
    if (path === "/history") {
      if (box.historyExpired) return new Response("not found", { status: 404 });
      const start = Number(url.searchParams.get("startHistoryId"));
      const history = box.added.filter((a) => a.historyId > start).map((a) => ({ id: String(a.historyId), messagesAdded: [{ message: a.message }] }));
      return Response.json({ historyId: String(box.historyId), ...(history.length ? { history } : {}) });
    }
    return new Response("not found", { status: 404 });
  }
}
