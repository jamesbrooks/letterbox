import { base64ToBytes, bytesToBase64 } from "./encoding";

async function importKey(secret: string): Promise<CryptoKey> {
  return crypto.subtle.importKey("raw", base64ToBytes(secret), "AES-GCM", false, ["encrypt", "decrypt"]);
}

export async function encryptToken(plain: string, email: string, secret: string): Promise<string> {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const sealed = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv, additionalData: new TextEncoder().encode(email) },
    await importKey(secret),
    new TextEncoder().encode(plain),
  );
  const out = new Uint8Array(iv.length + sealed.byteLength);
  out.set(iv);
  out.set(new Uint8Array(sealed), iv.length);
  return bytesToBase64(out);
}

export async function decryptToken(stored: string, email: string, secret: string): Promise<string> {
  const bytes = base64ToBytes(stored);
  const plain = await crypto.subtle.decrypt(
    { name: "AES-GCM", iv: bytes.slice(0, 12), additionalData: new TextEncoder().encode(email) },
    await importKey(secret),
    bytes.slice(12),
  );
  return new TextDecoder().decode(plain);
}
