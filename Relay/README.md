# Letterbox relay

A Cloudflare Worker with D1 that turns Gmail's Pub/Sub notices into APNs badge pushes for the Letterbox iPhone app. It holds a `gmail.metadata` refresh token per account (encrypted), the history id and Inbox unread count, and the registered devices.

- `GET /` and `/auth/*`: connect a Gmail account (asks for the register secret).
- `POST /pubsub`: Pub/Sub push endpoint, authenticated by Google's OIDC token.
- `POST /register`: the app registers its device token and APNs environment.

```sh
npm ci
npm run types   # generates worker-configuration.d.ts
npm test
npm run typecheck
```

Copy `wrangler.example.jsonc` to `wrangler.jsonc` before deploying. Secrets: `GOOGLE_CLIENT_SECRET`, `APNS_KEY`, `TOKEN_KEY`, `REGISTER_SECRET`.
