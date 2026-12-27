// MaaDrama — QPay төлбөр
// POST {action:"create", plan|"drama", drama?} → нэхэмжлэх + QR (нэвтэрсэн хэрэглэгч); утга: багц — драм — утас
// POST {action:"check", payment_id}   → төлөв шалгах
// GET/POST ?callback=1&payment_id=... → QPay callback
// GET ?ping=1                         → QPay холболт шалгах
// Secrets: QPAY_USERNAME, QPAY_PASSWORD, QPAY_INVOICE_CODE

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || Deno.env.get("SUPABASE_SECRET_KEY") || (() => { try { return Object.values(JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}"))[0] as string; } catch { return ""; } })();
const svcHeaders = (): Record<string, string> => SERVICE.startsWith("sb_") ? { apikey: SERVICE } : { apikey: SERVICE, Authorization: `Bearer ${SERVICE}` };
const QPAY_BASE = (Deno.env.get("QPAY_BASE_URL") || "https://merchant.qpay.mn").replace(/\/$/, "");

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};
const json = (data: unknown, status = 200) =>
  new Response(JSON.stringify(data), { status, headers: { ...CORS, "Content-Type": "application/json" } });

async function db(path: string, init: RequestInit = {}) {
  const r = await fetch(`${SB_URL}/rest/v1/${path}`, {
    ...init,
    headers: { ...svcHeaders(), "Content-Type": "application/json", Prefer: "return=representation", ...(init.headers || {}) },
  });
  const text = await r.text();
  if (!r.ok) throw new Error(`db ${path}: ${r.status} ${text}`);
  return text ? JSON.parse(text) : null;
}

async function currentUser(req: Request) {
  const auth = req.headers.get("Authorization") || "";
  if (!auth.startsWith("Bearer ")) return null;
  const r = await fetch(`${SB_URL}/auth/v1/user`, { headers: { apikey: SERVICE, Authorization: auth } });
  if (!r.ok) return null;
  const u = await r.json();
  return u?.id ? u : null;
}

let cached: { token: string; exp: number } | null = null;
async function qpayToken() {
  if (cached && Date.now() < cached.exp) return cached.token;
  const user = Deno.env.get("QPAY_USERNAME")?.trim(), pass = Deno.env.get("QPAY_PASSWORD")?.trim();
  if (!user || !pass) throw new Error("QPay тохиргоо (QPAY_USERNAME / QPAY_PASSWORD) алга байна");
  const r = await fetch(`${QPAY_BASE}/v2/auth/token`, { method: "POST", headers: { Authorization: "Basic " + btoa(`${user}:${pass}`), "Content-Type": "application/json" } });
  if (!r.ok) throw new Error(`QPay token: ${r.status} ${await r.text()}`);
  const t = await r.json();
  let exp = Date.now() + 25 * 60 * 1000;
  const e = Number(t.expires_in);
  if (e > 1e9) exp = e * 1000 - 60_000; else if (e > 60) exp = Date.now() + (e - 60) * 1000;
  cached = { token: t.access_token, exp };
  return t.access_token as string;
}

async function qpay(path: string, body: unknown) {
  const send = (t: string) => fetch(`${QPAY_BASE}${path}`, { method: "POST", headers: { Authorization: `Bearer ${t}`, "Content-Type": "application/json" }, body: JSON.stringify(body) });
  let r = await send(await qpayToken());
  if (r.status === 401) { cached = null; r = await send(await qpayToken()); }
  const text = await r.text();
  if (!r.ok) throw new Error(`QPay ${path}: ${r.status} ${text}`);
  return JSON.parse(text);
}

async function verifyAndGrant(p: { id: string; amount: number; status: string; qpay_invoice_id: string | null }) {
  if (p.status === "paid") return "paid";
  if (!p.qpay_invoice_id) return p.status;
  const res = await qpay("/v2/payment/check", { object_type: "INVOICE", object_id: p.qpay_invoice_id, offset: { page_number: 1, page_limit: 100 } });
  const rows: { payment_status?: string; payment_amount?: number | string }[] = res?.rows || [];
  const paidRows = rows.filter((r) => String(r.payment_status).toUpperCase() === "PAID");
  const paid = Math.max(paidRows.reduce((s, r) => s + Number(r.payment_amount || 0), 0), Number(res?.paid_amount || 0));
  if (paidRows.length && paid >= p.amount) {
    await db("rpc/grant_payment", { method: "POST", body: JSON.stringify({ p_payment: p.id }) });
    return "paid";
  }
  return "pending";
}

const lastCheck = new Map<string, number>();

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const url = new URL(req.url);
  try {
    if (url.searchParams.get("callback")) {
      const id = url.searchParams.get("payment_id") || "";
      if (/^[0-9a-f-]{36}$/i.test(id)) {
        const [p] = await db(`payments?id=eq.${id}&select=id,amount,status,qpay_invoice_id`);
        if (p) await verifyAndGrant(p);
      }
      return new Response("SUCCESS", { status: 200, headers: CORS });
    }
    if (url.searchParams.get("ping")) {
      try { await qpayToken(); return json({ qpay: "ok" }); } catch (e) { return json({ qpay: "error", detail: String((e as Error).message) }, 502); }
    }
    if (req.method !== "POST") return json({ error: "method" }, 405);
    const user = await currentUser(req);
    if (!user) return json({ error: "Нэвтэрнэ үү" }, 401);
    const body = await req.json().catch(() => ({}));

    if (body.action === "create") {
      const code = String(body.plan || "");
      if (!/^[a-z0-9_]{2,30}$/.test(code)) return json({ error: "Багц сонгоно уу" }, 400);
      let plan: any;
      if (code === "drama") {
        // Нэг драмыг дангаар нь түрээслэх — үнэ, хоногийг серверт dramas-аас авна
        const did = Number(body.drama);
        if (!Number.isInteger(did) || did <= 0) return json({ error: "Драм сонгоно уу" }, 400);
        const [d] = await db(`dramas?id=eq.${did}&published=eq.true&select=title,price,rent_days`);
        if (!d || !(Number(d.price) > 0)) return json({ error: "Энэ драмыг дангаар нь зардаггүй" }, 400);
        plan = { title: `Драм түрээс ${d.rent_days || 3} хоног`, amount: Number(d.price) };
      } else {
        [plan] = await db(`plans?code=eq.${code}&active=eq.true&select=*`);
        if (!plan) return json({ error: "Багц олдсонгүй" }, 400);
        if (plan.admin_only) {
          const adm = await db(`admins?user_id=eq.${user.id}&select=user_id`);
          if (!adm?.length) return json({ error: "Багц олдсонгүй" }, 400);
        }
      }
      const invoiceCode = Deno.env.get("QPAY_INVOICE_CODE")?.trim();
      if (!invoiceCode) throw new Error("QPAY_INVOICE_CODE тохируулаагүй байна");
      const amount = plan.amount as number;
      // Аль драмаас авсан (заавал биш) ба худалдан авагч — банкны гүйлгээний утга, админд харагдана
      const dramaId = Number.isInteger(Number(body.drama)) && Number(body.drama) > 0 ? Number(body.drama) : null;
      let dramaTitle = "";
      if (dramaId) { const [d] = await db(`dramas?id=eq.${dramaId}&select=title`); dramaTitle = (d?.title || "").replace(/\s+/g, " ").trim(); }
      const phone = String(user.phone || "").replace(/\D/g, "").slice(-8);
      const buyer = phone || String(user.email || "");
      const memo = (s: string) => s.replace(/[^\p{L}\p{N} @._+\-—:]/gu, "").slice(0, 120);
      const description = memo(`Хэрэглэгч-${buyer || "?"}-${plan.title.replace(/\s+/g, "")}${dramaTitle ? `-${dramaTitle.slice(0, 40)}` : ""}`);
      const [payment] = await db("payments", { method: "POST", body: JSON.stringify({ user_id: user.id, plan_code: code, amount, drama_id: dramaId, buyer: buyer || null }) });
      const inv = await qpay("/v2/invoice", {
        invoice_code: invoiceCode, sender_invoice_no: payment.id, invoice_receiver_code: "terminal",
        invoice_description: description, amount,
        callback_url: `${SB_URL}/functions/v1/qpay?callback=1&payment_id=${payment.id}`,
      });
      await db(`payments?id=eq.${payment.id}`, { method: "PATCH", body: JSON.stringify({ qpay_invoice_id: inv.invoice_id, ref: inv.invoice_id }) });
      return json({
        payment_id: payment.id, amount, description,
        qr_image: inv.qr_image || null, qr_text: inv.qr_text || null, short_url: inv.qPay_shortUrl || null,
        urls: (inv.urls || []).map((u: { name?: string; description?: string; logo?: string; link?: string }) => ({ name: u.description || u.name, logo: u.logo, link: u.link })),
      });
    }

    if (body.action === "check") {
      const id = String(body.payment_id || "");
      if (!/^[0-9a-f-]{36}$/i.test(id)) return json({ error: "payment_id" }, 400);
      const [p] = await db(`payments?id=eq.${id}&user_id=eq.${user.id}&select=id,amount,status,qpay_invoice_id`);
      if (!p) return json({ error: "Төлбөр олдсонгүй" }, 404);
      if (p.status === "paid") return json({ status: "paid" });
      const last = lastCheck.get(id) || 0;
      if (Date.now() - last < 10_000) return json({ status: p.status, throttled: true });
      lastCheck.set(id, Date.now());
      return json({ status: await verifyAndGrant(p) });
    }
    return json({ error: "action" }, 400);
  } catch (e) {
    console.error(e);
    return json({ error: String((e as Error).message || e) }, 500);
  }
});
