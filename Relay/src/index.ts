import { Relay, type Env } from "./relay";

const relay = new Relay({ fetch: (input, init) => fetch(input, init), now: () => Date.now() });

export default {
  fetch(request, env) {
    return relay.handle(request, env);
  },
} satisfies ExportedHandler<Env>;
