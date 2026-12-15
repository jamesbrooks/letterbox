# Google Cloud setup

Letterbox reads mail through the Gmail API, so it needs a Google Cloud project with an OAuth client. One project owned by your main Google account covers every account you sign in with. You don't need Workspace admin access.

## 1. Create the project

1. Open https://console.cloud.google.com/ signed in as your main account.
2. Create a project, for example `letterbox-personal`. Put its ID in `config.toml` under `[push] gcp_project`.

## 2. Enable APIs

In APIs & Services > Library, enable:

- Gmail API
- People API
- Cloud Pub/Sub API

You don't need the Admin SDK API. Letterbox reads the Workspace directory through the People API (`directory.readonly`).

## 3. OAuth consent screen (Google Auth Platform)

1. Audience: **External**.
2. App name `Letterbox`. Use your own address for user support and developer email.
3. Scopes:
   - `https://www.googleapis.com/auth/gmail.modify`
   - `https://www.googleapis.com/auth/gmail.compose`
   - `https://www.googleapis.com/auth/gmail.send`
   - `https://www.googleapis.com/auth/contacts.readonly`
   - `https://www.googleapis.com/auth/contacts.other.readonly`
   - `https://www.googleapis.com/auth/directory.readonly`
   - `https://www.googleapis.com/auth/pubsub` (requested only for the account that owns the project)
   - `openid`, `email`
4. Publishing status: **In production**. Don't submit it for verification. An unverified app in production shows a "Google hasn't verified this app" screen once per account (Advanced > Go to Letterbox), and its refresh tokens don't expire after 7 days the way Testing-mode tokens do. Unverified apps are limited to 100 users.

## 4. OAuth client

Letterbox uses an **iOS** OAuth client, which is what Google's Sign-In docs specify for macOS apps. It has no client secret. Sign-in uses PKCE, and Google redirects to the reversed client ID scheme, which `ASWebAuthenticationSession` catches, so there's no browser page or loopback server.

1. Credentials > Create credentials > OAuth client ID.
2. Application type **iOS**, with the bundle ID and team ID from `project.yml` (change both there if you build under your own Apple team). Leave App Store ID empty.
3. Copy the client ID (`<number>-<hash>.apps.googleusercontent.com`). Letterbox works out the redirect scheme from it, so it needs no separate setting.
4. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` (it's gitignored) and set:

   ```
   GOOGLE_CLIENT_ID = <number>-<hash>.apps.googleusercontent.com
   ```

5. Run `xcodegen generate` and rebuild. The build puts the ID in the app's Info.plist (`LBGoogleClientID`). Without it the app shows "Not Connected to Google" instead of the sign-in buttons.

You don't need the `.plist` Google offers to download. Keep it out of the repo.

The iPhone app has its own iOS client, made the same way with bundle ID `net.jamesbrooks.letterbox.ios`. Put its ID in the same file:

```
GOOGLE_IOS_CLIENT_ID = <number>-<hash>.apps.googleusercontent.com
```

On first launch the iPhone app asks for the config folder in Files (iCloud Drive › Letterbox). It never pulls from the Pub/Sub subscription, which belongs to the Mac.

## 5. Pub/Sub

Letterbox creates these on first run if they're missing, using the project owner's `pubsub` scope. To do it by hand:

1. Pub/Sub > Topics > create `letterbox-gmail`.
2. On the topic, add principal `gmail-api-push@system.gserviceaccount.com` with role **Pub/Sub Publisher**.
3. Create a **pull** subscription `letterbox-mac` on the topic, with a 60 s ack deadline and 1 day of message retention.

Gmail's `users.watch` for every account points at `projects/<project id>/topics/letterbox-gmail`.

## 6. First sign-in

If Google says a Workspace account's organisation has blocked the app, that Workspace restricts third-party apps and one of its admins has to allow Letterbox.

## SMTP

If an identity sends through SMTP, Letterbox asks for the password the first time it sends (or in Settings > Outgoing mail) and keeps it in the Keychain. It needs nothing in Google Cloud.
