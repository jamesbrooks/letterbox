import { base64urlToBytes } from "./encoding";

export const googleCertsURL = "https://www.googleapis.com/oauth2/v3/certs";
const issuers = new Set(["https://accounts.google.com", "accounts.google.com"]);
const clockSkewSeconds = 60;

export interface OidcExpectations {
  audience: string;
  email: string;
}

export class OidcError extends Error {}

type Jwk = JsonWebKey & { kid?: string };

export class GoogleOidcVerifier {
  private keys?: { byId: Map<string, CryptoKey>; expiresAt: number; fetchedAt: number };

  constructor(
    private readonly fetcher: typeof fetch,
    private readonly now: () => number,
  ) {}

  async verify(authorization: string | null, expect: OidcExpectations): Promise<Record<string, unknown>> {
    const match = authorization?.match(/^Bearer (.+)$/);
    if (!match) throw new OidcError("missing bearer token");
    const parts = match[1].split(".");
    if (parts.length !== 3) throw new OidcError("malformed token");
    const [h, p, s] = parts;
    const header = decodeJSON(h);
    const claims = decodeJSON(p);
    if (header.alg !== "RS256" || typeof header.kid !== "string") throw new OidcError("unexpected header");

    const key = await this.key(header.kid);
    const ok = await crypto.subtle.verify("RSASSA-PKCS1-v1_5", key, base64urlToBytes(s), new TextEncoder().encode(`${h}.${p}`));
    if (!ok) throw new OidcError("bad signature");

    const nowSeconds = this.now() / 1000;
    if (!issuers.has(String(claims.iss))) throw new OidcError("wrong issuer");
    if (claims.aud !== expect.audience) throw new OidcError("wrong audience");
    if (typeof claims.exp !== "number" || claims.exp + clockSkewSeconds < nowSeconds) throw new OidcError("expired");
    if (typeof claims.iat === "number" && claims.iat - clockSkewSeconds > nowSeconds) throw new OidcError("issued in the future");
    if (claims.email !== expect.email || claims.email_verified !== true) throw new OidcError("wrong service account");
    return claims;
  }

  private async key(kid: string): Promise<CryptoKey> {
    const now = this.now();
    const stale = !this.keys || this.keys.expiresAt <= now;
    const rotated = this.keys && !this.keys.byId.has(kid) && now - this.keys.fetchedAt > 5 * 60 * 1000;
    if (stale || rotated) await this.refresh();
    const key = this.keys!.byId.get(kid);
    if (!key) throw new OidcError("unknown key id");
    return key;
  }

  private async refresh(): Promise<void> {
    const res = await this.fetcher(googleCertsURL);
    if (!res.ok) throw new Error(`certs fetch failed: ${res.status}`);
    const body = (await res.json()) as { keys: Jwk[] };
    const byId = new Map<string, CryptoKey>();
    for (const jwk of body.keys) {
      if (!jwk.kid || jwk.kty !== "RSA") continue;
      const { kid, ...rest } = jwk;
      byId.set(kid, await crypto.subtle.importKey("jwk", { ...rest, alg: "RS256", ext: true }, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["verify"]));
    }
    const maxAge = Number(res.headers.get("cache-control")?.match(/max-age=(\d+)/)?.[1] ?? 3600);
    this.keys = { byId, expiresAt: this.now() + maxAge * 1000, fetchedAt: this.now() };
  }
}

function decodeJSON(part: string): Record<string, unknown> {
  try {
    return JSON.parse(new TextDecoder().decode(base64urlToBytes(part)));
  } catch {
    throw new OidcError("malformed token");
  }
}
