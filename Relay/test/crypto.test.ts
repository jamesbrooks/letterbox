import { env } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { ApnsClient } from "../src/apns";
import { base64urlToBytes } from "../src/encoding";
import { decryptToken, encryptToken } from "../src/tokens";

describe("refresh token encryption", () => {
  it("round-trips and uses a fresh IV each time", async () => {
    const a = await encryptToken("1//refresh", "person@example.com", env.TOKEN_KEY);
    const b = await encryptToken("1//refresh", "person@example.com", env.TOKEN_KEY);
    expect(a).not.toBe(b);
    expect(await decryptToken(a, "person@example.com", env.TOKEN_KEY)).toBe("1//refresh");
  });

  it("fails for another address", async () => {
    const sealed = await encryptToken("1//refresh", "person@example.com", env.TOKEN_KEY);
    await expect(decryptToken(sealed, "worker@example.org", env.TOKEN_KEY)).rejects.toThrow();
  });
});

describe("APNs provider token", () => {
  const config = { keyPem: env.APNS_KEY, keyId: "KEY1234567", teamId: "TEAM123456", topic: "com.example.letterbox" };

  it("is an ES256 JWT that verifies with the key's public half", async () => {
    const client = new ApnsClient(fetch, () => Date.parse("2026-12-15T00:00:00Z"));
    const token = await client.providerToken(config);
    const [h, p, s] = token.split(".");
    expect(JSON.parse(new TextDecoder().decode(base64urlToBytes(h)))).toEqual({ alg: "ES256", kid: "KEY1234567" });
    expect(JSON.parse(new TextDecoder().decode(base64urlToBytes(p)))).toEqual({ iss: "TEAM123456", iat: 1797292800 });
    const key = await crypto.subtle.importKey("jwk", JSON.parse(env.TEST_APNS_PUBLIC_JWK), { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
    expect(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, base64urlToBytes(s), new TextEncoder().encode(`${h}.${p}`))).toBe(true);
  });

  it("is reused for 50 minutes, then replaced", async () => {
    let now = Date.parse("2026-12-15T00:00:00Z");
    const client = new ApnsClient(fetch, () => now);
    const first = await client.providerToken(config);
    now += 49 * 60 * 1000;
    expect(await client.providerToken(config)).toBe(first);
    now += 2 * 60 * 1000;
    expect(await client.providerToken(config)).not.toBe(first);
  });
});
