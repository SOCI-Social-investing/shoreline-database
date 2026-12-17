/** Slack's own limit: an older request may be a recording being played back. */
const MAX_AGE_SECONDS = 5 * 60;

/**
 * Whether a request really came from our Slack app.
 *
 * Slack signs every request with a secret only it and we know:
 * https://api.slack.com/authentication/verifying-requests-from-slack
 * `body` must be the text exactly as received, before any parsing.
 */
export async function isFromSlack(headers: Headers, body: string, secret: string, nowSeconds = Date.now() / 1000): Promise<boolean> {
  const timestamp = headers.get("x-slack-request-timestamp") ?? "";
  const signature = headers.get("x-slack-signature") ?? "";
  if (!secret || !/^\d+$/.test(timestamp) || !/^v0=[0-9a-f]{64}$/.test(signature)) return false;
  if (Math.abs(nowSeconds - Number(timestamp)) > MAX_AGE_SECONDS) return false;

  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", encoder.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["verify"]);
  const sent = Uint8Array.from(signature.slice(3).match(/../g)!, (pair) => parseInt(pair, 16));
  // `verify` compares in constant time.
  return crypto.subtle.verify("HMAC", key, sent, encoder.encode(`v0:${timestamp}:${body}`));
}
