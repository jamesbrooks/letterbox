export type Environment = "sandbox" | "production";

export interface Device {
  token: string;
  environment: Environment;
}

export interface Account {
  email: string;
  refreshToken: string;
  historyId: string;
  inboxUnread: number;
}

export class Store {
  constructor(
    private readonly db: D1Database,
    private readonly now: () => number,
  ) {}

  async accounts(): Promise<Account[]> {
    const { results } = await this.db.prepare("SELECT email, refresh_token, history_id, inbox_unread FROM accounts ORDER BY email").all<Row>();
    return results.map(toAccount);
  }

  async account(email: string): Promise<Account | null> {
    const row = await this.db.prepare("SELECT email, refresh_token, history_id, inbox_unread FROM accounts WHERE email = ?").bind(email).first<Row>();
    return row ? toAccount(row) : null;
  }

  async saveAccount(account: Account): Promise<void> {
    await this.db
      .prepare(
        `INSERT INTO accounts (email, refresh_token, history_id, inbox_unread, updated_at) VALUES (?, ?, ?, ?, ?)
         ON CONFLICT(email) DO UPDATE SET refresh_token = excluded.refresh_token, history_id = excluded.history_id,
         inbox_unread = excluded.inbox_unread, updated_at = excluded.updated_at`,
      )
      .bind(account.email, account.refreshToken, account.historyId, account.inboxUnread, this.now())
      .run();
  }

  /** Moves an account on from `fromHistoryId`; false when another notice already did. */
  async advance(email: string, fromHistoryId: string, historyId: string, inboxUnread: number): Promise<boolean> {
    const result = await this.db
      .prepare("UPDATE accounts SET history_id = ?, inbox_unread = ?, updated_at = ? WHERE email = ? AND history_id = ?")
      .bind(historyId, inboxUnread, this.now(), email, fromHistoryId)
      .run();
    return result.meta.changes === 1;
  }

  async unifiedUnread(): Promise<number> {
    const row = await this.db.prepare("SELECT COALESCE(SUM(inbox_unread), 0) AS total FROM accounts").first<{ total: number }>();
    return row?.total ?? 0;
  }

  async saveDevice(device: Device): Promise<void> {
    await this.db
      .prepare(
        `INSERT INTO devices (token, environment, updated_at) VALUES (?, ?, ?)
         ON CONFLICT(token) DO UPDATE SET environment = excluded.environment, updated_at = excluded.updated_at`,
      )
      .bind(device.token, device.environment, this.now())
      .run();
  }

  async devices(): Promise<Device[]> {
    const { results } = await this.db.prepare("SELECT token, environment FROM devices").all<Device>();
    return results;
  }

  async deleteDevice(token: string): Promise<void> {
    await this.db.prepare("DELETE FROM devices WHERE token = ?").bind(token).run();
  }
}

interface Row {
  email: string;
  refresh_token: string;
  history_id: string;
  inbox_unread: number;
}

function toAccount(row: Row): Account {
  return { email: row.email, refreshToken: row.refresh_token, historyId: row.history_id, inboxUnread: row.inbox_unread };
}
