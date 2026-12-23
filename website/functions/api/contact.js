// Cloudflare Pages Function: POST /api/contact
// Receives the website's contact form and emails it to you through Resend (resend.com).
// Your address lives only in Cloudflare's encrypted settings, never in the page or this repo.
//
// Settings › Variables and Secrets in Cloudflare Pages:
//   RESEND_API_KEY  (secret)  API key from resend.com › API Keys, "Sending access" is enough.
//   CONTACT_TO      (secret)  Where messages go. Without a verified domain in Resend this must be
//                             the address you signed up to Resend with.
//   CONTACT_FROM    (optional) Sender, e.g. "RoomyDisk <hello@yourdomain>" once a domain is verified.
//                             Defaults to Resend's shared test sender.
//   TURNSTILE_SECRET (optional) Cloudflare Turnstile secret, if you turn on the bot check (see README).
//   CONTACT_ORIGINS (optional) Comma-separated extra sites whose pages may post here, e.g. a custom domain.
//
// The pages are served by BeeStaff (roomydisk.beestaff.ai), which serves files only, so the form posts
// here across sites: those origins get CORS headers, every other one is refused.

const TOPICS = ["Question", "Idea", "Problem", "Other"];
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/;
const ORIGINS = ["https://roomydisk.beestaff.ai", "https://roomydisk.pages.dev"];

// The CORS headers for a page on one of our sites; none for anyone else (or a same-site post).
function corsFor(request, env) {
  const origin = request.headers.get("origin");
  if (!origin) return {};
  const extra = String(env.CONTACT_ORIGINS || "").split(",").map((o) => o.trim()).filter(Boolean);
  if (!ORIGINS.includes(origin) && !extra.includes(origin)) return null;
  return { "access-control-allow-origin": origin, vary: "Origin" };
}

function reply(body, status = 200, cors = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store", ...cors },
  });
}

// The browser's preflight before a cross-site JSON post.
export function onRequestOptions({ request, env }) {
  const cors = corsFor(request, env);
  if (!cors) return new Response(null, { status: 403 });
  return new Response(null, {
    status: 204,
    headers: { ...cors, "access-control-allow-methods": "POST", "access-control-allow-headers": "content-type", "access-control-max-age": "86400" },
  });
}

function esc(s) {
  return s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

export async function onRequestPost(context) {
  const cors = corsFor(context.request, context.env);
  if (!cors) return reply({ ok: false, error: "This form only takes messages from the RoomyDisk website." }, 403);
  const res = await handlePost(context);
  for (const [name, value] of Object.entries(cors)) res.headers.set(name, value);
  return res;
}

async function handlePost({ request, env }) {
  let data;
  try {
    const type = request.headers.get("content-type") || "";
    data = type.includes("application/json") ? await request.json() : Object.fromEntries(await request.formData());
  } catch {
    return reply({ ok: false, error: "The form couldn't be read. Please try again." }, 400);
  }

  // Bots fill the hidden "website" field or submit within a second of the page loading.
  // Pretend it worked and drop it.
  const elapsed = Date.now() - Number(data.started || 0);
  if (String(data.website || "").trim() || (data.started && elapsed < 2500)) return reply({ ok: true });

  const name = String(data.name || "").trim().slice(0, 100);
  const email = String(data.email || "").trim().slice(0, 200);
  const message = String(data.message || "").trim().slice(0, 5000);
  const topic = TOPICS.includes(data.topic) ? data.topic : "Other";

  if (!EMAIL_RE.test(email)) return reply({ ok: false, field: "email", error: "Please enter an email address we can reply to." }, 400);
  if (message.length < 10) return reply({ ok: false, field: "message", error: "Please write a few more words." }, 400);

  if (env.TURNSTILE_SECRET) {
    const check = await fetch("https://challenges.cloudflare.com/turnstile/v0/siteverify", {
      method: "POST",
      body: new URLSearchParams({
        secret: env.TURNSTILE_SECRET,
        response: String(data["cf-turnstile-response"] || ""),
        remoteip: request.headers.get("CF-Connecting-IP") || "",
      }),
    }).then((r) => r.json()).catch(() => ({ success: false }));
    if (!check.success) return reply({ ok: false, error: "The bot check didn't pass. Please reload the page and try again." }, 400);
  }

  // Secrets pasted into a settings page often carry a stray space or newline.
  const apiKey = String(env.RESEND_API_KEY || "").trim();
  const to = String(env.CONTACT_TO || "").trim();
  const from = String(env.CONTACT_FROM || "").trim();
  if (!apiKey || !to) {
    return reply({ ok: false, error: "The contact form isn't connected yet. Please open an issue on GitHub instead." }, 503);
  }

  const subject = `RoomyDisk website: ${topic}${name ? " from " + name : ""}`;
  const text = `${message}\n\n--\nFrom: ${name || "(no name)"} <${email}>\nTopic: ${topic}\nSent from the RoomyDisk website. Reply to this email to answer.`;
  const html =
    `<div style="font:15px/1.55 -apple-system,Segoe UI,sans-serif;color:#111">` +
    `<p style="white-space:pre-wrap;margin:0 0 20px">${esc(message)}</p>` +
    `<p style="color:#666;font-size:13px;border-top:1px solid #ddd;padding-top:12px;margin:0">` +
    `From ${esc(name || "(no name)")} &lt;${esc(email)}&gt; · Topic: ${esc(topic)}<br>Sent from the RoomyDisk website. Reply to this email to answer.</p></div>`;

  // One key per submission, so a retry can never deliver the same message twice.
  const idempotencyKey = `contact-${crypto.randomUUID()}`;
  const payload = JSON.stringify({
    from: from || "RoomyDisk website <onboarding@resend.dev>",
    to: [to],
    reply_to: email,
    subject,
    text,
    html,
  });
  const send = () =>
    fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        authorization: `Bearer ${apiKey}`,
        "content-type": "application/json",
        "idempotency-key": idempotencyKey,
      },
      body: payload,
    });

  // Retry once on a network error or a 5xx; other errors are final.
  let res;
  try { res = await send(); } catch { res = null; }
  if (!res || res.status >= 500) {
    await new Promise((r) => setTimeout(r, 800));
    try { res = await send(); } catch { res = null; }
  }
  if (!res) return reply({ ok: false, error: "Your message couldn't be sent just now. Please try again in a minute." }, 502);

  const result = await res.json().catch(() => ({}));
  if (res.ok) console.log("contact email sent", result.id);
  else console.error("contact email failed", res.status, result.name || "", result.message || "");

  if (res.status === 429) return reply({ ok: false, error: "Lots of messages today. Please try again tomorrow." }, 503);
  // "reason" is Resend's error code (such as validation_error); it names no secret and helps the site owner.
  if (!res.ok) return reply({ ok: false, reason: result.name || `http_${res.status}`, error: "Your message couldn't be sent just now. Please try again in a minute." }, 502);
  return reply({ ok: true });
}

export function onRequest() {
  return new Response("Use POST.", { status: 405, headers: { allow: "POST" } });
}
