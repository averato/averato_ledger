# Merchant checkout: taking AVER on a website or at a till

*Averato Ledger, P-9 (20 Dec 2026). For a company that sells in Averato City: a web shop, a café's till, a service
desk.*

## 1. The idea in one paragraph

The shop asks the Ledger for a **payment request** (amount, what for, its own order number) with a **merchant key**.
It sends the customer to the **payment page** (`/pay/<request_id>`), or shows that page's QR code at the till. The
customer pays from the Averato Messenger: one signature, as for any payment. The page then returns the customer to the
shop, and the shop's server is told by a **signed webhook** (`ledger.payment_request.paid`). Payment is final when the
webhook says so, never because the customer came back. There is no fee. AVER goes straight to the shop's account;
Averato never holds it.

```
shop server ──POST /v1/payment-requests (merchant key)──▶ Ledger ── request_id
customer    ──────────────── /pay/<request_id> ─────────▶ payment page ── Averato Messenger (customer signs)
Ledger      ── final on Averato Chain ── webhook ledger.payment_request.paid (signed) ──▶ shop server
payment page ── when paid ── redirect to success_url ──▶ shop ("thank you", order already marked paid)
```

## 2. Merchant keys

A key belongs to **one payee** of a company (a participant with a company behind it). It may only:

- create payment requests to that payee, read them, and cancel open ones;
- subscribe to the payee's `ledger.payment_request.paid` webhook.

It reaches nothing else: no balances, no history, no refunds, no transfers. Any other path answers 401
`not_for_a_merchant_key`. Refunds stay with the company's own people and its wallet's signature (§6).

The company's owner or operator manages keys (signed in as the company):

| Call | Body | Answer |
|---|---|---|
| `POST /v1/merchant-keys` | `{"payee_id": "…", "label": "Web shop"}` | `201 {"key_id", "key": "avk_…", …}`: **the key is shown once** |
| `GET /v1/merchant-keys?payee_id=…` | | each key's label, first characters, created, last used, revoked |
| `POST /v1/merchant-keys/:key_id/revoke` | `{"payee_id": "…"}` | refused from the next call on |

Keep a key on the shop's server or the till only, never in a web page's JavaScript. Use one key per place (web shop,
till 1, till 2), so that one can be revoked alone.

## 3. Asking for a payment

```
POST /v1/payment-requests
Authorization: Bearer avk_…
Idempotency-Key: <required on every POST: a fresh UUID per new request, the same one when retrying it>
{"amount": "1200000",                      // µAVER: 1.2 AVER (1 AVER = 1 kWh)
 "purpose": "Order 1001",                  // shown to the customer, up to 200 characters
 "ref": "1001",                            // the shop's own order number, returned in the webhook
 "items": [{"name": "Coffee", "quantity": 2}],              // optional, up to 20, shown to the customer
 "expires_in": 900,                        // seconds, 30 to 3600 (default 300)
 "success_url": "https://shop.example/thanks?order=1001",   // optional: where the page returns after payment
 "cancel_url": "https://shop.example/cart"}                 // optional: "back to the shop" before paying
```

The answer is `201` with `request_id`, a 6-character `short_code` (for a person to type) and `state: "open"`.
Return addresses must be `https://` (or `http://localhost` while developing). Refusals: `bad_amount`, `bad_expiry`,
`bad_items`, `bad_url`, and `403` for another payee than the key's.

States: `open` → `paying` (a payment is under way; a second one is refused) → `paid`; or `expired`, `cancelled`. A
payment that fails or is not signed opens the request again. A request is paid once, with exactly its amount, to
exactly its payee: the Ledger checks both before the customer signs.

`GET /v1/payment-requests/:request_id` (the key) shows the state at any time; `POST …/:request_id/cancel` withdraws
an open one.

`GET /v1/payment-requests?state=paid&limit=50` lists the payee's requests, newest first: each with `request_id`,
`short_code`, `amount`, `purpose`, `ref`, `state`, `created_at`, `paid_at` and `refunded`. A key lists its own payee's.
The company's owner, operators and viewers add `participant_id=<company>`. `state` can be `open`, `paid`,
`expired`, `cancelled`, `paying` or `all`; `limit` is at most 200.

## 4. The payment page

Send the customer to `https://<city>/pay/<request_id>` (on the test city: the messenger's address). It shows who asks
(the company's name), how much, what for, and the items, and lets the customer pay with the Averato Messenger: on a
phone, directly; on a computer, by scanning its QR code. When the payment is final it goes to `success_url`, with
`request_id` added.

At a till, show the same page (or its QR code) on the customer-facing screen; the 6-character code works for a
customer who prefers to type it.

The page reads `GET /v1/checkout/:request_id`. It needs no key, because the id cannot be guessed, and it shows only
what the customer sees: payee name, amount, purpose, items, state, expiry, `cancel_url`, and `success_url` only once
paid.

## 5. The webhook: how the shop learns it is paid

Once, with the key (or as the company): `POST /v1/webhook-subscriptions {"url": "https://shop.example/averato"}` →
`201 {"subscription_id", "secret"}`. **The secret is shown once.** A key's subscription receives only
`ledger.payment_request.paid`.

Each event is a POST with a JSON body, and two headers:

- `X-Averato-Signature: t=<unix seconds>,v1=<hex HMAC-SHA256 of "<t>.<raw body>" with the secret>`
- `X-Averato-Event-Id: <n>`

```json
{"event_id": 4711, "event_type": "ledger.payment_request.paid", "aggregate": "request:<request_id>",
 "business_unit": "payments", "created_at": "2026-12-20T10:15:02Z",
 "data": {"request_id": "…", "payee_id": "…", "ref": "1001", "amount": "1200000", "operation_id": "…"}}
```

The shop should:

1. **Check the signature on the raw body** (before parsing it), and that `t` is within 5 minutes of now.
2. **Check `data.ref` and `data.amount` against its order**, then mark the order paid. Do it once: the same event can
   arrive more than once, so key by `event_id` or `request_id`.
3. Answer `2xx` quickly. Anything else is retried with growing pauses for 24 hours, in order.

Node:

```js
import crypto from 'node:crypto'
function verify(rawBody, header, secret) {
  const { t, v1 } = Object.fromEntries(header.split(',').map((kv) => kv.split('=')))
  if (Math.abs(Date.now() / 1000 - Number(t)) > 300) return false
  const want = crypto.createHmac('sha256', secret).update(`${t}.${rawBody}`).digest('hex')
  return crypto.timingSafeEqual(Buffer.from(want), Buffer.from(v1 || ''))
}
```

Python:

```python
import hmac, hashlib, time
def verify(raw_body: bytes, header: str, secret: str) -> bool:
    parts = dict(kv.split("=", 1) for kv in header.split(","))
    if abs(time.time() - int(parts["t"])) > 300:
        return False
    want = hmac.new(secret.encode(), parts["t"].encode() + b"." + raw_body, hashlib.sha256).hexdigest()
    return hmac.compare_digest(want, parts.get("v1", ""))
```

PHP:

```php
function averato_verify(string $raw, string $header, string $secret): bool {
    parse_str(str_replace(',', '&', $header), $p);
    if (abs(time() - (int)$p['t']) > 300) return false;
    return hash_equals(hash_hmac('sha256', $p['t'] . '.' . $raw, $secret), $p['v1'] ?? '');
}
```

A shop that cannot receive webhooks can instead ask `GET /v1/payment-requests/:request_id` with its key until
`state` is `paid` (every few seconds, while the customer is paying).

## 6. Refunds

A paid request is refunded by the company's own owner or operator, never by a key: `POST
/v1/payment-requests/:request_id/refund {"key": "full" | "<your refund id>", "amount": "full" | "<µAVER>",
"reason": "…"}`. The company's wallet signs it, and the AVER goes back to whoever paid, whom the shop never learns.
Partial refunds add up to at most what was paid; the same `key` twice is the same refund. A refund that was never signed (cancelled, expired or failed) doesn't count, so the rest can be refunded again with a
new `key`. The payee's side (its members and its key) sees each request's `refunded` total and its `refunds` (`key`,
`amount`, `reason`, `state`, `at`, `tx_hash`) on `GET /v1/payment-requests/:request_id`. The payer's view of the same
request doesn't show them.

## 7. Trying it on the test city

Test AVER has no value; every new account gets 100 from the faucet. Ask the platform for a test company, payee and
merchant key, then use `examples/demo-shop` (a single file, no dependencies): it asks for a payment, sends the
customer to the payment page, receives the webhook, and shows the order as paid only after the webhook.
