export const gmailScope = "https://www.googleapis.com/auth/gmail.metadata";
export const authURL = "https://accounts.google.com/o/oauth2/v2/auth";
export const tokenURL = "https://oauth2.googleapis.com/token";
const gmailBase = "https://gmail.googleapis.com/gmail/v1/users/me";

export class GmailError extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message);
  }
}

export interface OAuthClient {
  clientId: string;
  clientSecret: string;
}

export interface HistoryMessage {
  id: string;
  threadId?: string;
  labelIds?: string[];
}

export interface HistoryPage {
  historyId: string;
  added: HistoryMessage[];
}

export class GoogleClient {
  private accessTokens = new Map<string, { token: string; expiresAt: number }>();

  constructor(
    private readonly fetcher: typeof fetch,
    private readonly now: () => number,
  ) {}

  async exchangeCode(client: OAuthClient, code: string, redirectURI: string): Promise<{ accessToken: string; refreshToken?: string }> {
    const body = await this.tokenRequest({
      grant_type: "authorization_code",
      code,
      redirect_uri: redirectURI,
      client_id: client.clientId,
      client_secret: client.clientSecret,
    });
    return { accessToken: body.access_token, refreshToken: body.refresh_token };
  }

  async accessToken(client: OAuthClient, email: string, refreshToken: string): Promise<string> {
    const cached = this.accessTokens.get(email);
    if (cached && cached.expiresAt > this.now()) return cached.token;
    const body = await this.tokenRequest({
      grant_type: "refresh_token",
      refresh_token: refreshToken,
      client_id: client.clientId,
      client_secret: client.clientSecret,
    });
    this.accessTokens.set(email, { token: body.access_token, expiresAt: this.now() + (body.expires_in - 60) * 1000 });
    return body.access_token;
  }

  forget(email: string): void {
    this.accessTokens.delete(email);
  }

  async profile(accessToken: string): Promise<{ emailAddress: string; historyId: string }> {
    return this.gmail(accessToken, "/profile");
  }

  async inboxUnread(accessToken: string): Promise<number> {
    const label = await this.gmail<{ threadsUnread?: number }>(accessToken, "/labels/INBOX");
    return label.threadsUnread ?? 0;
  }

  async history(accessToken: string, startHistoryId: string): Promise<HistoryPage> {
    const added: HistoryMessage[] = [];
    let historyId = startHistoryId;
    let pageToken: string | undefined;
    do {
      const query = new URLSearchParams({ startHistoryId, historyTypes: "messageAdded", maxResults: "500" });
      if (pageToken) query.set("pageToken", pageToken);
      const page = await this.gmail<{
        historyId: string;
        nextPageToken?: string;
        history?: { messagesAdded?: { message: HistoryMessage }[] }[];
      }>(accessToken, `/history?${query}`);
      for (const h of page.history ?? []) for (const a of h.messagesAdded ?? []) added.push(a.message);
      historyId = page.historyId;
      pageToken = page.nextPageToken;
    } while (pageToken);
    return { historyId, added };
  }

  private async gmail<T>(accessToken: string, path: string): Promise<T> {
    const res = await this.fetcher(`${gmailBase}${path}`, { headers: { authorization: `Bearer ${accessToken}` } });
    if (!res.ok) throw new GmailError(res.status, `gmail ${path.split("?")[0]}: ${res.status}`);
    return (await res.json()) as T;
  }

  private async tokenRequest(params: Record<string, string>): Promise<{ access_token: string; refresh_token?: string; expires_in: number }> {
    const res = await this.fetcher(tokenURL, {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams(params),
    });
    if (!res.ok) throw new GmailError(res.status, `token request: ${res.status}`);
    return (await res.json()) as { access_token: string; refresh_token?: string; expires_in: number };
  }
}
