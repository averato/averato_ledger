// A demo shop for merchant checkout (docs/MERCHANT_CHECKOUT.md): one file, Node 20+, no dependencies.
//   LEDGER_URL=https://…  MERCHANT_KEY=avk_…  PAY_PAGE=https://…/pay  SHOP_URL=http://localhost:8790  node shop.mjs
// It asks the Ledger for a payment, sends the customer to the payment page, and marks the order paid only when the
// signed webhook says so (the customer coming back proves nothing). Orders are kept in memory.
import http from 'node:http'
import crypto from 'node:crypto'

const { LEDGER_URL, MERCHANT_KEY, PAY_PAGE, SHOP_URL = 'http://localhost:8790', WEBHOOK_URL } = process.env
if (!LEDGER_URL || !MERCHANT_KEY || !PAY_PAGE) throw new Error('LEDGER_URL, MERCHANT_KEY and PAY_PAGE are required')
const port = Number(new URL(SHOP_URL).port || 8790)
const products = { coffee: { name: 'Coffee', amount: 1_200_000n }, banitsa: { name: 'Banitsa', amount: 2_500_000n } }
const orders = new Map()            // order id → { product, request_id, state }
let secret = process.env.WEBHOOK_SECRET || null

async function ledger(method, path, body) {
  const r = await fetch(LEDGER_URL + path, {
    method,
    headers: { authorization: `Bearer ${MERCHANT_KEY}`, 'content-type': 'application/json', 'idempotency-key': crypto.randomUUID() },
    body: body && JSON.stringify(body),
  })
  const j = await r.json().catch(() => ({}))
  if (!r.ok) throw new Error(`${method} ${path}: ${r.status} ${j.code || ''} ${j.detail || ''}`)
  return j
}

export function verify(raw, header, key) {
  const p = Object.fromEntries((header || '').split(',').map((kv) => kv.split('=')))
  if (!p.t || Math.abs(Date.now() / 1000 - Number(p.t)) > 300) return false
  const want = crypto.createHmac('sha256', key).update(`${p.t}.${raw}`).digest('hex')
  return want.length === (p.v1 || '').length && crypto.timingSafeEqual(Buffer.from(want), Buffer.from(p.v1))
}

const aver = (u) => (Number(u) / 1e6).toFixed(2)
const page = (body) => `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Demo shop</title><body style="font-family:system-ui;max-width:32rem;margin:2rem auto;padding:0 1rem">${body}</body>`

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, SHOP_URL)
  const send = (s, html, h = {}) => { res.writeHead(s, { 'content-type': 'text/html; charset=utf-8', ...h }); res.end(html) }
  try {
    if (req.method === 'GET' && url.pathname === '/') {
      return send(200, page(`<h1>Demo shop</h1>${Object.entries(products).map(([id, p]) =>
        `<form method="post" action="/buy"><input type="hidden" name="p" value="${id}">${p.name}, ${aver(p.amount)} AVER <button>Pay with AVER</button></form>`).join('')}`))
    }
    if (req.method === 'POST' && url.pathname === '/buy') {
      let b = ''; for await (const c of req) b += c
      const p = products[new URLSearchParams(b).get('p')]
      if (!p) return send(400, page('No such product'))
      const order = String(1000 + orders.size + 1)
      const r = await ledger('POST', '/v1/payment-requests', {
        amount: String(p.amount), purpose: `Demo shop order ${order}`, ref: order, items: [{ name: p.name, quantity: 1 }],
        expires_in: 900, success_url: `${SHOP_URL}/orders/${order}`, cancel_url: `${SHOP_URL}/`,
      })
      orders.set(order, { product: p.name, amount: p.amount, request_id: r.request_id, state: 'awaiting payment' })
      return send(303, '', { location: `${PAY_PAGE}/${r.request_id}` })
    }
    if (req.method === 'GET' && url.pathname.startsWith('/orders/')) {
      const o = orders.get(url.pathname.slice(8))
      if (!o) return send(404, page('No such order'))
      return send(200, page(`<h1>Order ${url.pathname.slice(8)}</h1><p>${o.product}, ${aver(o.amount)} AVER</p>
        <p><b>${o.state}</b></p>${o.state === 'paid' ? '' : '<p>Waiting for the payment to be confirmed…</p><meta http-equiv="refresh" content="3">'}`))
    }
    if (req.method === 'POST' && url.pathname === '/averato-webhook') {
      let raw = ''; for await (const c of req) raw += c
      if (!secret || !verify(raw, req.headers['x-averato-signature'], secret)) return send(401, 'bad signature')
      const ev = JSON.parse(raw)
      if (ev.event_type === 'ledger.payment_request.paid') {
        const o = orders.get(ev.data.ref)
        if (o && o.request_id === ev.data.request_id && BigInt(ev.data.amount) === o.amount && o.state !== 'paid') {
          o.state = 'paid'
          console.log(`order ${ev.data.ref} paid (event ${ev.event_id})`)
        }
      }
      return send(200, 'ok')
    }
    send(404, page('Not found'))
  } catch (e) {
    console.error(e.message)
    send(502, page(`Could not ask for the payment: ${e.message}`))
  }
})

if (!secret && WEBHOOK_URL) {
  const s = await ledger('POST', '/v1/webhook-subscriptions', { url: WEBHOOK_URL })
  secret = s.secret
  console.log(`webhook subscribed: ${s.subscription_id} → ${WEBHOOK_URL} (keep WEBHOOK_SECRET for restarts)`)
}
server.listen(port, () => console.log(`demo shop on ${SHOP_URL}`))
