// Setup type definitions for built-in Supabase Runtime APIs
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";
import { isFromSlack } from "./slack-signature.ts";
// Helper to parse Slack's x-www-form-urlencoded payload
function parseSlackBody(bodyText) {
  const params = new URLSearchParams(bodyText);
  const data = {};
  for (const [key, value] of params.entries())data[key] = value;
  return data;
}
Deno.serve(async (req)=>{
  console.info("⚡ Slack /impersonate triggered");
  try {
    // Slack only sends POST requests
    if (req.method !== "POST") {
      return new Response("Only POST allowed", {
        status: 405
      });
    }
    // This makes a link that signs in as anyone, so only our Slack app may ask.
    // Without the secret nothing can be checked, and nothing is allowed.
    const bodyText = await req.text();
    const signingSecret = Deno.env.get("SLACK_SIGNING_SECRET")?.trim() ?? "";
    if (!signingSecret) console.error("SLACK_SIGNING_SECRET is not set; refusing every request");
    if (!await isFromSlack(req.headers, bodyText, signingSecret)) {
      console.warn("Refused a request that isn't from our Slack app");
      return new Response("Unauthorized", {
        status: 401
      });
    }
    const slackData = parseSlackBody(bodyText);
    const email = slackData.text?.trim();
    const channel = slackData.channel_name; // Slack field is channel_name
    // Only respond to a specific channel if needed
    if (channel && channel !== "shoreline-impersonate") {
      console.log("Ignored command from channel:", channel);
      return new Response(JSON.stringify({
        response_type: "ephemeral",
        text: "⚠️ This command can only be used in #shoreline-impersonate."
      }), {
        status: 200,
        headers: {
          "Content-Type": "application/json"
        }
      });
    }
    if (!email) {
      return new Response(JSON.stringify({
        response_type: "ephemeral",
        text: "⚠️ Please provide an email, e.g. `/impersonate user@example.com`"
      }), {
        status: 200,
        headers: {
          "Content-Type": "application/json"
        }
      });
    }
    const supabaseUrl = Deno.env.get("SUPABASE_URL");
    const supabaseKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (!supabaseUrl || !supabaseKey) {
      console.error("Missing Supabase environment variables");
      return new Response(JSON.stringify({
        response_type: "ephemeral",
        text: "❌ Server misconfigured. Missing Supabase credentials."
      }), {
        status: 200,
        headers: {
          "Content-Type": "application/json"
        }
      });
    }
    // Initialize Supabase admin client
    const supabaseAdmin = createClient(supabaseUrl, supabaseKey);
    const { data: list, error: listError } = await supabaseAdmin.auth.admin.listUsers();
    const user = list.users.find((u)=>u.email === email);
    if (listError || !user) {
      return new Response(JSON.stringify({
        response_type: "ephemeral",
        text: "❌ Incorrect email address."
      }), {
        status: 200,
        headers: {
          "Content-Type": "application/json"
        }
      });
    }
    // Generate magic link
    const { data, error } = await supabaseAdmin.auth.admin.generateLink({
      type: "magiclink",
      email,
      options: {
        redirectTo: "https://app.hirewithshoreline.com/home"
      }
    });
    if (error) {
      console.error("❌ Error generating magic link:", error.message);
      return new Response(JSON.stringify({
        response_type: "ephemeral",
        text: `❌ Failed to generate magic link: ${error.message}`
      }), {
        status: 200,
        headers: {
          "Content-Type": "application/json"
        }
      });
    }
    // Never log the link: it signs in as this person.
    console.log("✅ Magic link generated:", { email, requestedBy: slackData.user_name, slackUserId: slackData.user_id });
    // Respond publicly in Slack
    return new Response(JSON.stringify({
      response_type: "ephemeral",
      text: `✅ Magic link for *${email}*:\n${data?.properties?.action_link}`
    }), {
      status: 200,
      headers: {
        "Content-Type": "application/json"
      }
    });
  } catch (err) {
    console.error("❌ Unexpected error:", err);
    return new Response(JSON.stringify({
      response_type: "ephemeral",
      text: "❌ An unexpected error occurred while generating the link."
    }), {
      status: 200,
      headers: {
        "Content-Type": "application/json"
      }
    });
  }
});
