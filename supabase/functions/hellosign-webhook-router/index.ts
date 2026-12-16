// @ts-nocheck
/**
 * The Dropbox Sign account has ONE callback URL shared by production and staging.
 * It points here, and this forwards each signature event to the right backend:
 * test-mode requests go to staging, live ones to production.
 *
 * Deployed to the PRODUCTION project only, and by hand:
 *   supabase functions deploy hellosign-webhook-router --no-verify-jwt \
 *     --project-ref krzhosadvjdetijqvggz
 *
 * Dropbox Sign treats any reply without "Hello API Event Received" as a failure,
 * and clears the callback URL after 10 failures in a row.
 */
import { serve } from "https://deno.land/std@0.168.0/http/server.ts";

const PRODUCTION_WEBHOOK =
  "https://api.hirewithshoreline.com/api/documents/hellosign/webhook";
const STAGING_WEBHOOK =
  "https://api-staging.hirewithshoreline.com/api/documents/hellosign/webhook";

const FORWARDED_EVENTS = new Set([
  "signature_request_signed",
  "signature_request_all_signed",
]);

const acknowledge = () =>
  new Response("Hello API Event Received", { status: 200 });

/** Dropbox Sign posts multipart/form-data with the event in a `json` field. */
async function parseEvent(req) {
  const contentType = req.headers.get("content-type") || "";
  if (contentType.includes("multipart/form-data")) {
    const json = (await req.formData()).get("json");
    return typeof json === "string" ? JSON.parse(json) : null;
  }
  if (contentType.includes("application/json")) return await req.json();
  return null;
}

async function handler(req) {
  let event = null;
  try {
    event = await parseEvent(req);
  } catch (parseErr) {
    console.error("Could not parse Dropbox Sign event", {
      operation: "parseEvent",
      error: parseErr.message,
    });
  }

  if (!FORWARDED_EVENTS.has(event?.event?.event_type)) return acknowledge();

  const isTest = Boolean(event.signature_request?.test_mode);
  const target = isTest ? STAGING_WEBHOOK : PRODUCTION_WEBHOOK;
  const context = {
    signatureRequestId: event.signature_request?.signature_request_id,
    eventType: event.event.event_type,
    target,
  };

  // A 500 makes Dropbox Sign retry the event later.
  try {
    const res = await fetch(target, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(event),
    });
    if (!res.ok) {
      console.error("Forwarding failed", { ...context, status: res.status, body: await res.text() });
      return new Response("Forwarding failed", { status: 500 });
    }
  } catch (forwardErr) {
    console.error("Forwarding failed", { ...context, error: forwardErr.message });
    return new Response("Forwarding failed", { status: 500 });
  }

  console.log("Forwarded event", context);
  return acknowledge();
}

serve(handler);
