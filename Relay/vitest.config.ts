import { generateKeyPairSync, randomBytes } from "node:crypto";
import { cloudflareTest, readD1Migrations } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";

export default defineConfig(async () => {
  const apns = generateKeyPairSync("ec", { namedCurve: "P-256" });
  return {
    plugins: [
      cloudflareTest({
        wrangler: { configPath: "./wrangler.example.jsonc" },
        miniflare: {
          bindings: {
            TEST_MIGRATIONS: await readD1Migrations("./migrations"),
            TEST_APNS_PUBLIC_JWK: JSON.stringify(apns.publicKey.export({ format: "jwk" })),
            APNS_KEY: apns.privateKey.export({ format: "pem", type: "pkcs8" }) as string,
            TOKEN_KEY: randomBytes(32).toString("base64"),
            REGISTER_SECRET: "test-register-secret",
            GOOGLE_CLIENT_SECRET: "test-client-secret",
          },
        },
      }),
    ],
    test: { setupFiles: ["./test/setup.ts"] },
  };
});
