import type { D1Migration } from "cloudflare:test";
import type { Env as RelayEnv } from "../src/relay";

declare global {
  namespace Cloudflare {
    interface Env extends RelayEnv {
      TEST_MIGRATIONS: D1Migration[];
      TEST_APNS_PUBLIC_JWK: string;
    }
  }
}
