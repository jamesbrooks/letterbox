import { ApnsClient, isGone, type ApnsConfig, type ApnsPush } from "./apns";
import { Store, type Account, type Environment } from "./db";
import { base64ToBytes, base64url, constantTimeEqual } from "./encoding";
import { GmailError, GoogleClient, authURL, gmailScope, type HistoryMessage, type OAuthClient } from "./google";
import { GoogleOidcVerifier, OidcError } from "./oidc";
import { decryptToken, encryptToken } from "./tokens";

export interface Env {
  DB: D1Database;
  GOOGLE_CLIENT_ID: string;
  GOOGLE_CLIENT_SECRET: string;
  PUBSUB_AUDIENCE: string;
  PUBSUB_SERVICE_ACCOUNT: string;
  APNS_TEAM_ID: string;
  APNS_KEY_ID: string;
  APNS_KEY: string;
  APNS_TOPIC: string;
  TOKEN_KEY: string;
  REGISTER_SECRET: string;
  ALERTS: string;
}

export interface Deps {
  fetch: typeof fetch;
  now: () => number;
}

const stateCookie = "relay_state";
const skippedLabels = ["SENT", "DRAFT", "SPAM", "TRASH"];

export class Relay {
  private readonly google: GoogleClient;
  private readonly oidc: GoogleOidcVerifier;
  private readonly apns: ApnsClient;

  constructor(private readonly deps: Deps) {
    this.google = new GoogleClient(deps.fetch, deps.now);
    this.oidc = new GoogleOidcVerifier(deps.fetch, deps.now);
    this.apns = new ApnsClient(deps.fetch, deps.now);
  }

  async handle(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    const route = `${request.method} ${url.pathname}`;
    switch (route) {
      case "GET /":
        return html(signInPage());
      case "POST /auth/start":
        return this.startSignIn(request, env);
      case "GET /auth/callback":
        return this.finishSignIn(request, env);
      case "POST /register":
        return this.register(request, env);
      case "POST /pubsub":
        return this.pubsub(request, env);
      default:
        return new Response("Not found", { status: 404 });
    }
  }

  private store(env: Env): Store {
    return new Store(env.DB, this.deps.now);
  }

  private async startSignIn(request: Request, env: Env): Promise<Response> {
    const form = await request.formData().catch(() => null);
    const secret = form?.get("secret");
    if (typeof secret !== "string" || !constantTimeEqual(secret, env.REGISTER_SECRET)) {
      return html(signInPage("That secret is wrong."), 403);
    }
    const state = base64url(crypto.getRandomValues(new Uint8Array(24)));
    const params = new URLSearchParams({
      client_id: env.GOOGLE_CLIENT_ID,
      redirect_uri: callbackURL(request),
      response_type: "code",
      scope: gmailScope,
      access_type: "offline",
      prompt: "consent",
      state,
    });
    return new Response(null, {
      status: 303,
      headers: {
        location: `${authURL}?${params}`,
        "set-cookie": `${stateCookie}=${state}; Path=/auth; HttpOnly; Secure; SameSite=Lax; Max-Age=600`,
      },
    });
  }

  private async finishSignIn(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    const state = url.searchParams.get("state");
    const cookie = readCookie(request, stateCookie);
    if (!state || !cookie || !constantTimeEqual(state, cookie)) return html(resultPage("Sign-in expired. Start again."), 400);
    const code = url.searchParams.get("code");
    if (!code) return html(resultPage(`Google said: ${escapeHTML(url.searchParams.get("error") ?? "no code")}`), 400);

    const tokens = await this.google.exchangeCode(oauthClient(env), code, callbackURL(request));
    if (!tokens.refreshToken) return html(resultPage("Google sent no refresh token. Remove the relay's access in your Google account and try again."), 400);
    const profile = await this.google.profile(tokens.accessToken);
    const email = profile.emailAddress.toLowerCase();
    await this.store(env).saveAccount({
      email,
      refreshToken: await encryptToken(tokens.refreshToken, email, env.TOKEN_KEY),
      historyId: profile.historyId,
      inboxUnread: await this.google.inboxUnread(tokens.accessToken),
    });
    this.google.forget(email);
    return html(resultPage(`Connected ${escapeHTML(email)}.`), 200, { "set-cookie": `${stateCookie}=; Path=/auth; Max-Age=0` });
  }

  private async register(request: Request, env: Env): Promise<Response> {
    const auth = request.headers.get("authorization") ?? "";
    if (!constantTimeEqual(auth, `Bearer ${env.REGISTER_SECRET}`)) return new Response("Unauthorized", { status: 401 });
    const body = (await request.json().catch(() => null)) as { token?: unknown; environment?: unknown } | null;
    const token = body?.token;
    const environment = body?.environment;
    if (typeof token !== "string" || !/^[0-9a-f]{64,200}$/i.test(token) || (environment !== "sandbox" && environment !== "production")) {
      return new Response("Bad request", { status: 400 });
    }
    const store = this.store(env);
    await store.saveDevice({ token: token.toLowerCase(), environment: environment as Environment });
    return Response.json({ badge: await store.unifiedUnread() });
  }

  private async pubsub(request: Request, env: Env): Promise<Response> {
    try {
      await this.oidc.verify(request.headers.get("authorization"), {
        audience: env.PUBSUB_AUDIENCE,
        email: env.PUBSUB_SERVICE_ACCOUNT,
      });
    } catch (e) {
      if (e instanceof OidcError) return new Response("Unauthorized", { status: 401 });
      throw e;
    }

    const notice = await readNotice(request);
    if (!notice) return ack();
    const store = this.store(env);
    const account = await store.account(notice.emailAddress.toLowerCase());
    if (!account || !isNewer(notice.historyId, account.historyId)) return ack();

    try {
      await this.process(account, store, env);
    } catch (e) {
      if (e instanceof GmailError) {
        console.log(`pubsub ${account.email}: ${e.message}`);
        if (e.status === 400) return ack();
        if (e.status === 401) this.google.forget(account.email);
        return new Response("Gmail unavailable", { status: 503 });
      }
      throw e;
    }
    return ack();
  }

  private async process(account: Account, store: Store, env: Env): Promise<void> {
    const refreshToken = await decryptToken(account.refreshToken, account.email, env.TOKEN_KEY);
    const accessToken = await this.google.accessToken(oauthClient(env), account.email, refreshToken);

    let historyId: string;
    let added: HistoryMessage[];
    try {
      ({ historyId, added } = await this.google.history(accessToken, account.historyId));
    } catch (e) {
      if (!(e instanceof GmailError) || e.status !== 404) throw e;
      historyId = (await this.google.profile(accessToken)).historyId;
      added = [];
    }
    const unread = await this.google.inboxUnread(accessToken);
    if (!(await store.advance(account.email, account.historyId, historyId, unread))) return;

    const badge = await store.unifiedUnread();
    const newMail = env.ALERTS === "on" ? newUnreadInbox(added) : [];
    const pushes: ApnsPush[] = newMail.map((message) => ({
      pushType: "alert",
      priority: 10,
      payload: {
        aps: { alert: { title: "New Mail" }, badge, sound: "default", "mutable-content": 1 },
        account: account.email,
        messageId: message.id,
      },
    }));
    if (pushes.length === 0 && unread !== account.inboxUnread) {
      pushes.push({ pushType: "alert", priority: 10, payload: { aps: { badge } } });
    }
    if (pushes.length > 0) await this.send(pushes, store, env);
  }

  private async send(pushes: ApnsPush[], store: Store, env: Env): Promise<void> {
    const devices = await store.devices();
    const config = apnsConfig(env);
    const results = await Promise.all(devices.flatMap((device) => pushes.map((push) => this.apns.send(config, device, push))));
    const gone = new Set<string>();
    for (const result of results) {
      if (isGone(result)) gone.add(result.device.token);
      else if (result.status !== 200) console.log(`apns ${result.status} ${result.reason ?? ""}`);
    }
    for (const token of gone) await store.deleteDevice(token);
  }
}

export function newUnreadInbox(added: HistoryMessage[]): HistoryMessage[] {
  const seen = new Set<string>();
  return added.filter((m) => {
    const labels = m.labelIds ?? [];
    const keep = !seen.has(m.id) && labels.includes("INBOX") && labels.includes("UNREAD") && !labels.some((l) => skippedLabels.includes(l));
    seen.add(m.id);
    return keep;
  });
}

function isNewer(candidate: string, current: string): boolean {
  try {
    return BigInt(candidate) > BigInt(current);
  } catch {
    return true;
  }
}

async function readNotice(request: Request): Promise<{ emailAddress: string; historyId: string } | null> {
  try {
    const body = (await request.json()) as { message?: { data?: string } };
    const data = JSON.parse(new TextDecoder().decode(base64ToBytes(body.message?.data ?? "")));
    if (typeof data.emailAddress !== "string" || (typeof data.historyId !== "string" && typeof data.historyId !== "number")) return null;
    return { emailAddress: data.emailAddress, historyId: String(data.historyId) };
  } catch {
    return null;
  }
}

function oauthClient(env: Env): OAuthClient {
  return { clientId: env.GOOGLE_CLIENT_ID, clientSecret: env.GOOGLE_CLIENT_SECRET };
}

function apnsConfig(env: Env): ApnsConfig {
  return { keyPem: env.APNS_KEY, keyId: env.APNS_KEY_ID, teamId: env.APNS_TEAM_ID, topic: env.APNS_TOPIC };
}

function callbackURL(request: Request): string {
  return `${new URL(request.url).origin}/auth/callback`;
}

function readCookie(request: Request, name: string): string | null {
  for (const part of (request.headers.get("cookie") ?? "").split(";")) {
    const [key, ...rest] = part.trim().split("=");
    if (key === name) return rest.join("=");
  }
  return null;
}

function ack(): Response {
  return new Response(null, { status: 204 });
}

function html(body: string, status = 200, headers: Record<string, string> = {}): Response {
  return new Response(body, { status, headers: { "content-type": "text/html; charset=utf-8", ...headers } });
}

function escapeHTML(s: string): string {
  return s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
}

function page(content: string): string {
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Letterbox relay</title><style>body{font:16px -apple-system,system-ui,sans-serif;max-width:28rem;margin:3rem auto;padding:0 1rem}
input,button{font:inherit;padding:.5rem;width:100%;box-sizing:border-box;margin:.25rem 0}</style></head><body><h1>Letterbox relay</h1>${content}</body></html>`;
}

function signInPage(error?: string): string {
  return page(`${error ? `<p><strong>${escapeHTML(error)}</strong></p>` : ""}
<p>Connect a Gmail account so the relay can keep your iPhone's badge current. It reads labels, counts and message ids, never mail.</p>
<form method="post" action="/auth/start"><input type="password" name="secret" placeholder="Relay secret" autocomplete="current-password" required>
<button type="submit">Sign in with Google</button></form>`);
}

function resultPage(message: string): string {
  return page(`<p>${message}</p><p><a href="/">Connect another account</a></p>`);
}
