import { base64url, base64urlJSON, pemToDer } from "./encoding";
import type { Device } from "./db";

const tokenLifetimeMs = 50 * 60 * 1000;

export interface ApnsConfig {
  keyPem: string;
  keyId: string;
  teamId: string;
  topic: string;
}

export interface ApnsPush {
  payload: Record<string, unknown>;
  pushType: "alert";
  priority: 10 | 5;
}

export type ApnsResult = { device: Device; status: number; reason?: string };

export class ApnsClient {
  private cached?: { token: string; issuedAt: number; keyId: string };

  constructor(
    private readonly fetcher: typeof fetch,
    private readonly now: () => number,
  ) {}

  async providerToken(config: ApnsConfig): Promise<string> {
    const now = this.now();
    if (this.cached && this.cached.keyId === config.keyId && now - this.cached.issuedAt < tokenLifetimeMs) {
      return this.cached.token;
    }
    const key = await crypto.subtle.importKey(
      "pkcs8",
      pemToDer(config.keyPem),
      { name: "ECDSA", namedCurve: "P-256" },
      false,
      ["sign"],
    );
    const unsigned = `${base64urlJSON({ alg: "ES256", kid: config.keyId })}.${base64urlJSON({ iss: config.teamId, iat: Math.floor(now / 1000) })}`;
    const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(unsigned));
    const token = `${unsigned}.${base64url(sig)}`;
    this.cached = { token, issuedAt: now, keyId: config.keyId };
    return token;
  }

  async send(config: ApnsConfig, device: Device, push: ApnsPush): Promise<ApnsResult> {
    const host = device.environment === "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com";
    const res = await this.fetcher(`https://${host}/3/device/${device.token}`, {
      method: "POST",
      headers: {
        authorization: `bearer ${await this.providerToken(config)}`,
        "apns-topic": config.topic,
        "apns-push-type": push.pushType,
        "apns-priority": String(push.priority),
        "content-type": "application/json",
      },
      body: JSON.stringify(push.payload),
    });
    if (res.ok) return { device, status: res.status };
    const body = (await res.json().catch(() => ({}))) as { reason?: string };
    return { device, status: res.status, reason: body.reason };
  }
}

export function isGone(result: ApnsResult): boolean {
  return result.status === 410 || (result.status === 400 && result.reason === "BadDeviceToken");
}
