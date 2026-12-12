// Talking to the Fetchly app through its native messaging host.

export const HOST = "com.dangkhoabach.fetchly";

export interface Item {
  id: number;
  title: string;
  status: "queued" | "downloading" | "paused" | "finishing" | "completed" | "error" | "canceled";
  percent?: number;
  speed?: string;
}

export interface Reply {
  ok: boolean;
  /**
   * invalid, late and failed come from the app; notRunning from the host
   * when the app isn't open; noHost and timeout from here.
   */
  error?: "invalid" | "late" | "failed" | "notRunning" | "noHost" | "timeout";
  message?: string;
  app?: string;
  version?: string;
  items?: Item[];
}

/** One message, and its answer within `timeoutMs`. Never throws. */
export async function send(message: Record<string, unknown>, timeoutMs: number): Promise<Reply> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<Reply>((resolve) => {
    timer = setTimeout(() => resolve({ ok: false, error: "timeout" }), timeoutMs);
  });
  const answer = chrome.runtime
    .sendNativeMessage(HOST, { v: 1, ...message })
    .then((reply) => reply as Reply)
    // No manifest for the host, or a host that couldn't start: the app
    // isn't installed, or is an older version.
    .catch((error: unknown): Reply => ({ ok: false, error: "noHost", message: String(error) }));
  try {
    return await Promise.race([answer, timeout]);
  } finally {
    clearTimeout(timer);
  }
}

/** The Cookie header the browser would send to `url`. */
export async function cookieHeader(url: string): Promise<string | undefined> {
  try {
    const cookies = await chrome.cookies.getAll({ url });
    return cookies.length > 0 ? cookies.map((cookie) => `${cookie.name}=${cookie.value}`).join("; ") : undefined;
  } catch {
    // No permission for the site: the app downloads without them.
    return undefined;
  }
}
