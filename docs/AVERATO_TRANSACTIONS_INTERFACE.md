# Transactions interface: citizens, companies and investors

**Version:** 0.4, 23 November 2026: phases 1-3 built (citizens with the proposed D23, D24); full names (D25).
**Part of:** Averato Ledger, phase L3 ([AVERATO_LEDGER_SPEC.md](AVERATO_LEDGER_SPEC.md) §10, §16); see the architecture in [AVERATO_LEDGER_ARCHITECTURE.md](AVERATO_LEDGER_ARCHITECTURE.md)
**Asked for by the owner (23 Nov 2026):** one place where Averato citizens and companies see all their transactions and the actions that go with them; and the same as part of the Averato Investment Platform.

## 1. What it is

**One view of everything that happened, or still has to happen, to a participant's AVER (or AVERi):**
- **Money moved:** payments made and received, rewards, charges, energy created, settlements, AVERi bought, issued and retired.
- **What is still open:** payments waiting for the wallet's signature, transactions on their way, orders waiting for euros.
- **What went wrong:** refused, expired, cancelled or lost operations, with the reason in plain words.
- **What can be done now:** sign, cancel, pay the euros, verify on the chain, get a receipt, download a statement.

**It is the same view in three places, fed by one Ledger endpoint:**

| Who | Where | Signs in with |
|---|---|---|
| **Companies** (operators, producers, food producers, …) | The portal, Averato Utils → Averato AVER → **Activity** | Their Core account (as today) |
| **Citizens** (GeoGame players, people who buy or earn AVER) | **A citizen page**, `city.averato.com/aver` (D23) | **Their own wallet** (D24) |
| **Investors** | The Investment Platform, Portfolio → **AVERi** | Their Investment Platform account (as today) |

## 2. The activity of a participant

**Each item** is one operation, in any state, with:

| Field | Shown as |
|---|---|
| When | Date and time (local); "pending" ones on top |
| What | Plain words: "You paid", "You received", "GeoGame reward", "Energy delivered by you (12 kWh)", "Energy settled", "Charge: quote by agent", "AVERi ordered", "AVERi issued", "Shares entered in the book", … |
| Who | The other side **by its full name**: a company's legal name, a person's full name (D25: transparency); a rule's name for rewards and charges |
| Amount | +/− AVER (or AVERi), and the kWh it stands for |
| Purpose | What the payer wrote (kept by Averato, never on the chain) |
| State | Waiting for your signature · On its way · **Final** · Refused (why) · Expired · Cancelled · Lost |
| Actions | **Sign now** (opens the wallet with the exact text) · **Cancel** · **Verify** (the chain transaction, its block, its events) · **Receipt** (PDF/print) |

**Above the list:**
- the balance, with what is on its way out;
- for a consumer, the energy debt and its due date;
- for an investor, AVERi per project.

**Filters:** period, kind (payments, rewards, energy, settlements, AVERi), state, and counterparty. Free text searches purpose and counterparty.

**Statements:** monthly or for any period, as PDF and CSV. They give the opening balance, every final item and the closing balance, and add up exactly; the journal guarantees it.

**Notifications:** a new item can be sent by e-mail, SMS or push, as each person chose. This uses the platform's notification channels and the Ledger's events.

## 3. Citizens (D23, D24)

**Today:** citizens' accounts are of type `person`, bound to their own Ethereum wallet, so their AVER moves only with that wallet. Nothing ties them to a password account.

**Proposal:**
- **Sign in with the same wallet (D24),** using "Sign-In with Ethereum" (EIP-4361): the page shows a one-time text, the wallet signs it, and the Ledger checks it against the person's registered address. There is no password and no Core account to create, and only the person holding the wallet can see the account.
- **The page (D23):** a mobile-first page for citizens on `city.averato.com/aver`, separate from the B2B portal, with the same components. GeoGame links to it from the player's profile.
- **Names:** everyone is shown by full name, persons too (D25). The names stay off the chain.

## 4. Companies

The portal's Averato AVER page (built) gains the **Activity** list above, in place of today's history of final movements only. The Producer desk links its history to the same view.

## 5. Investors (Investment Platform)

Portfolio → **AVERi**, one list per investor:

| Item | Actions |
|---|---|
| AVERi ordered for a project: amount in kWh, the locked price, the euros | **Pay**: the project company's bank details and reference (from Averato Payments) |
| Euros confirmed by the project's company | — |
| AVERi issued | Verify |
| Shares entered in the book of partners (VClaw) | Verify; extract from the book |
| Refund / order cancelled (subscription lapsed) | — |

**How the data flows:**
- the Investment Platform's backend reads the Ledger as `service.investment` (`aip_ledger`), so the investor's browser never talks to the Ledger directly;
- the Ledger shows only the investor's own AVERi.

**To switch on:** set `ledger_url` in the Investment Platform's container configuration. The integration is built but off in production today.

## 6. The Ledger endpoint (shared)

`GET /v1/accounts/{participant}/activity?from=&to=&kind=&state=&q=&before=&limit=`
- **Includes:** every operation where the participant pays, receives or is the subject (energy readings, settlements, rules, AVERi), in any state, newest first, paged by `before`.
- **Each item:** kind, direction and amount, the counterparty's full name, purpose, rule, state, error code with its plain explanation, the chain transaction and block, AVERi project. It also lists the actions the viewer may take now (`sign`, `cancel`, `verify`, `receipt`).
- **Who may read:** as for balances. The participant's company, services acting for it, admins; a citizen signed in with their wallet; the Investment Platform for its investors.

A statement endpoint follows: `GET /v1/accounts/{participant}/statement?from=&to=&format=pdf|csv|json`.

## 7. Decisions

| # | Decision | Proposal |
|---|---|---|
| D23 | Where citizens see their AVER | A mobile-first citizen page `city.averato.com/aver`, linked from GeoGame |
| D24 | How citizens sign in | With their own wallet (Sign-In with Ethereum), no password account |
| D25 | What a participant sees of other persons | **Full names, persons and companies alike** (decided 23 Nov 2026: "a nickname is not enough, we need transparency in Averato City"); off the chain, in the Ledger's database |
| D26 | Switching on AVERi in the Investment Platform's production | When VClaw has answered questions 13a–13d |

## 8. Phases

1. **The Ledger activity endpoint,** and the companies' Activity list in the portal.
2. **The Investment Platform's AVERi list,** built now and switched on per D26.
3. **Citizens:** wallet sign-in in the Ledger, and the citizen page (after D23, D24).
4. **Statements** (PDF/CSV) and notifications for all three.

**Built (23 Nov 2026), phase 1:**
- **The Ledger:** `GET /v1/accounts/{id}/activity` (`al_activity`), tested end to end (23 cases).
- **The portal:** the **Activity** list on Averato AVER and the Producer desk, with filters, Sign now, Cancel, Verify, a printable Receipt and paging. Checked in a browser.
- **A fix found on the way:** a payment the chain refused (another wallet's signature) stored the SDK's raw message. The gateway now stores `REFUSED_ON_CHAIN`, explained in plain words.

**Built (23 Nov 2026), phase 2:** the Investment Platform's portfolio shows **AVERi**.
- **Orders:** project, euros, AVERi, the locked price, the status, and, while waiting, the project company's bank account and reference.
- **Movements:** the investor's AVERi movements from the Ledger, with their chain blocks.
- **The backend:** `GET /api/averi/{investor}`, for the investor itself or staff, through `aip_ledger`.
- **Checked:** end to end, with the platform in demo mode and a stand-in Ledger (sign → order → panel); the platform's 62 tests pass.
- **Visibility:** the panel only appears when the platform works with the Ledger (D26).

**Built (23 Nov 2026), phase 3: citizens.**
- **The Ledger:**
  - `POST /v1/citizen/challenge` gives a one-time Sign-In with Ethereum (EIP-4361) text for the wallet's address, valid 10 minutes;
  - `POST /v1/citizen/session` takes its signature by the person's registered wallet (checked by aver-gateway, `POST /v1/eth-signer`). The text is used once, and the answer is an 8-hour token for that one person (role `citizen`).
  - The token sees and acts only for its own account: balance, activity, paying, signing.
  - Tested: a wallet without an account, another wallet's signature, reusing the text, another account.
- **The portal:** a public page `/aver`, mobile first. The citizen signs in with the wallet and sees their name, balance and AVER id, pays others, and sees their activity with receipts. The portal passes the citizen's Ledger token through `/api/aver-citizen/*`.
- **Checked:** in a phone-sized browser.
- **Open:** serving it at `city.averato.com/aver` is a hosting change in the web server (D23). Until then it is on the portal's address.

