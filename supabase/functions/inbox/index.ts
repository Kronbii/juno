// Juno's server inbox. The iPhone's App Intents (Back Tap, Shortcuts, Siri)
// run without the app and can't use its Supabase session (refreshing it from
// Swift would rotate the refresh token and sign the app out). So each phone
// holds a per-device upload secret instead: the app registers its SHA-256
// (RPC juno_register_device) and hands the secret to the intents. An intent
// POSTs its entry here with the secret in `x-juno-device`; this function
// stores it in juno_inbox for the device's owner, and any signed-in device
// drains the inbox on sync (lib/core/sync/server_inbox.dart).
//
// Deployed with verify_jwt = false (supabase/config.toml): the device secret
// is the credential. Body: one item, or {"items": [...]} with at most 20.
// Item contract: lib/core/ios/intent_inbox.dart. Quota: 300 items per device
// per UTC day, counted on the device row (juno_device_take).
import { createClient } from "jsr:@supabase/supabase-js@2";

const MAX_ITEMS = 20;
const MAX_ITEM_BYTES = 4096;
const MAX_BODY = MAX_ITEMS * MAX_ITEM_BYTES + 1024;
const DAILY_LIMIT = 300;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const TEXT_FIELDS = ["currency", "category", "scope", "type", "note", "text", "at"];

type Item = Record<string, string | number>;

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const encoder = new TextEncoder();
const byteLength = (s: string) => encoder.encode(s).length;

function reply(status: number, body: unknown) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8" },
  });
}

async function sha256Hex(s: string): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(s)));
  return Array.from(digest, (b) => b.toString(16).padStart(2, "0")).join("");
}

/** The item with only the known fields, or null when it breaks the contract. */
function clean(raw: unknown): Item | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  if (byteLength(JSON.stringify(raw)) > MAX_ITEM_BYTES) return null;
  const r = raw as Record<string, unknown>;
  if (typeof r.id !== "string" || !UUID.test(r.id)) return null;
  const out: Item = { id: r.id.toLowerCase() };
  const amount = r.amount ?? null;
  if (amount !== null) {
    if (typeof amount !== "number" || !Number.isFinite(amount)) return null;
    out.amount = amount;
  }
  for (const key of TEXT_FIELDS) {
    const value = r[key] ?? null;
    if (value === null) continue;
    if (typeof value !== "string") return null;
    out[key] = value;
  }
  return out;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return reply(405, { error: { code: "method" } });

  const secret = req.headers.get("x-juno-device") ?? "";
  if (secret.length < 16 || secret.length > 256) return reply(401, { error: { code: "auth" } });
  const hash = await sha256Hex(secret);
  const { data: device, error: lookupError } = await admin
    .from("juno_devices").select("user_id").eq("token_hash", hash).maybeSingle();
  if (lookupError) {
    console.error("inbox: device lookup failed", lookupError.code);
    return reply(503, { error: { code: "unavailable" } });
  }
  if (!device) return reply(401, { error: { code: "auth" } });

  const raw = await req.text();
  if (byteLength(raw) > MAX_BODY) return reply(413, { error: { code: "too_large" } });
  let body: unknown;
  try {
    body = JSON.parse(raw);
  } catch {
    return reply(400, { error: { code: "bad_json" } });
  }
  const list = body && typeof body === "object" && !Array.isArray(body) && "items" in body
    ? (body as { items: unknown }).items
    : [body];
  if (!Array.isArray(list) || list.length > MAX_ITEMS) return reply(400, { error: { code: "bad_items" } });

  // Keyed by id: a repeated id in one request is stored once.
  const items = new Map<string, Item>();
  for (let i = 0; i < list.length; i++) {
    const item = clean(list[i]);
    if (!item) return reply(400, { error: { code: "bad_item", index: i } });
    items.set(item.id as string, item);
  }
  if (items.size === 0) return reply(200, { ok: true, stored: 0 });

  // Counts what was sent, duplicates included; also stamps last_used_at.
  const { data: allowed, error: quotaError } = await admin.rpc("juno_device_take", {
    p_hash: hash,
    p_n: items.size,
    p_limit: DAILY_LIMIT,
  });
  if (quotaError) {
    console.error("inbox: quota check failed", quotaError.code);
    return reply(503, { error: { code: "unavailable" } });
  }
  if (allowed !== true) return reply(429, { error: { code: "quota" } });

  const rows = [...items.values()].map((item) => ({ user_id: device.user_id, id: item.id, item }));
  const { data: inserted, error: insertError } = await admin
    .from("juno_inbox")
    .upsert(rows, { onConflict: "user_id,id", ignoreDuplicates: true })
    .select("id");
  if (insertError) {
    console.error("inbox: insert failed", insertError.code);
    return reply(503, { error: { code: "unavailable" } });
  }
  return reply(200, { ok: true, stored: inserted?.length ?? 0 });
});
