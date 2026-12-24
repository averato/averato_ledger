# Averato Ledger, AVER and AVERi: architecture

| | |
|---|---|
| **Document** | Architecture description of the Averato Ledger and its two tokens (views after ISO/IEC/IEEE 42010); companion to [ARCHITECTURE.md](ARCHITECTURE.md), continuing its diagram numbers (D19 onwards) |
| **Version** | 1.0, 23 November 2026 |
| **Specification** | [AVERATO_LEDGER_SPEC.md](AVERATO_LEDGER_SPEC.md) v0.8.3 (the decisions D1–D22 referred to here are there, §17) |
| **Related** | [AVERATO_LEDGER.md](AVERATO_LEDGER.md) (why an æternity Hyperchain), [AVERATO_PRODUCER_DESK.md](AVERATO_PRODUCER_DESK.md), [AVER_METER_READINGS.md](AVER_METER_READINGS.md) (with TechUpgrade), [AVERATO_LEDGER_VCLAW_QUESTIONS.md](AVERATO_LEDGER_VCLAW_QUESTIONS.md), `averato_ledger/README.md` |

Diagrams are written in Mermaid, as in the main architecture document.

---

## 1. What this architecture records

The Averato City ecosystem gets its own internal money, kept on its own ledger:

| | **AVER** | **AVERi** |
|---|---|---|
| **Is** | The currency for energy, goods and services inside Averato City | The token for paying for shares in investment projects |
| **Worth** | **1 AVER = 1 kWh** of electricity delivered to and used inside the ecosystem | **1 AVERi = 1 MWh** (1 000 kWh) at the current euro price of a kWh (1 kWh = 1 000 µAVERi) |
| **Created** | Only by metered energy: a licensed producer's delivery, matched with a consumer's use, hour by hour (`EnergyMint`) | Only when the investor's euros have reached the project's own company (ДПК), confirmed by Averato Payments |
| **Destroyed** | Only when a consumer settles the energy it received | Only when VClaw enters the investor's shares in the book of partners (or on a refund) |
| **Euros** | Bought from licensed producers below the market price of a kWh and sold back to them at the same price (§7a of the spec: designed, not built) | Bought only for euros, which fund the project's equipment |
| **Moves** | Between registered participants, signed by the payer (a company's own wallet; an agent within limits its company signed) | Never between holders (until D21 decides otherwise) |
| **Contract** | `AverToken` + `EnergyMint` | `AveriToken` |

**The two never mix:** separate contracts, keys, journal accounts and reconciliation, and nothing converts one into the other.

**Five architectural decisions (owner, 22–23 November 2026):**
1. **A private æternity Hyperchain run by Averato,** on its own DGX machines, rather than a public chain or a database alone. The ledger is shared, verifiable and tamper-evident, and nobody outside controls it.
2. **Isolation:** no connection to any public blockchain or to the Internet. The Hyperchain's parent chain is Averato Clock, a private proof-of-work chain on the same machines.
3. **Energy backing:** AVER exists only for energy actually delivered and used inside the ecosystem, so supply follows real activity and there is no inflation.
4. **Producers are the gate to euros:** licensed electricity producers sell AVER for euros and buy it back. Euros never move inside the ecosystem.
5. **AVERi is separate** from AVER, for investment only.

**Status:** everything below runs on the development node and on Averato Chain on DGX 1, and is tested, **except where marked *designed*.** Real use waits for VClaw's legal opinion (the letter's 17 questions plus AVERi's).

## 2. Views

| # | View | Section |
|---|---|---|
| D19 | System context | §2.1 |
| D20 | Containers | §2.2 |
| D21 | Averato Chain and Averato Clock | §2.3 |
| D22 | Contracts and roles | §2.4 |
| D23 | Accounts and who holds which key | §2.5 |
| D24 | Deployment | §2.6 |
| D25 | Trust boundaries | §2.7 |
| D26–D30 | Key flows | §3 |

### 2.1 D19: System context

```mermaid
flowchart TB
    subgraph people["Participants"]
        PROD["Licensed electricity producers"]
        CONS["Consumers inside Averato City<br/>(vending-machine operators, DGX nodes, chargers)"]
        COMP["Companies and people<br/>(buyers, sellers, GeoGame players)"]
        INV["Investors"]
        VCL["VClaw<br/>(law firm; books of partners)"]
        ADM["Averato administrators<br/>(2-of-3 multisig)"]
    end
    subgraph averato["Averato City Platform"]
        LED["Averato Ledger<br/>(AVER, AVERi)"]
        PAY["Averato Payments<br/>(euros, non-custodial)"]
        AIP["Averato Investment Platform"]
        BU["Business units<br/>(GeoGame, Agents, Vending Unit)"]
        PORTAL["Portal<br/>(Producer desk, wallets)"]
    end
    CHAIN[("Averato Chain + Averato Clock<br/>private, isolated")]
    TU["TechUpgrade<br/>(meters: the meter gateway)"]
    BANK["Banks, Ethereum<br/>(where euros move)"]

    PROD -- "desk, wallet signatures" --> PORTAL
    COMP -- "wallet signatures (MetaMask)" --> PORTAL
    INV --> AIP
    VCL -- "issue close, book entries" --> AIP
    ADM -- "rules, prices, registrations" --> LED
    PORTAL --> LED
    BU -- "credits, charges" --> LED
    AIP -- "AVERi orders, retirements" --> LED
    LED -- "payment requests; follows its events" --> PAY
    PAY --- BANK
    TU -- "signed hourly meter readings" --> LED
    LED --> CHAIN
```

### 2.2 D20: Containers

```mermaid
flowchart LR
    subgraph ledger["averato_ledger"]
        AL["al (Erlang/Nova, :8783)<br/>participants, energy, operations,<br/>policy, AVERi, journal, reconciliation, outbox"]
        DB[("PostgreSQL<br/>averato_ledger")]
        GW["aver-gateway (Node, :8140, internal)<br/>æternity SDK, system keys, keystore"]
        AL --- DB
        AL -- "bearer token" --> GW
    end
    subgraph chain["Averato Chain"]
        V["aver-v1..3<br/>validators"]
        C["aver-clock-1..3<br/>parent chain"]
        V -- "polls (2 of 3 must agree)" --> C
    end
    COMPILER["aver-compiler<br/>(Sophia, localhost)"]
    GW --> V
    GW --> COMPILER
    PAY["averato_payments (pg)"]
    AIP["averato_investment (aip)"]
    AL -- "service.ledger: payment requests;<br/>follows /v1/events" --> PAY
    AIP -- "service.investment" --> AL
    METERS["TechUpgrade meter gateway<br/>(service.meters)"] --> AL
    PORTAL["portal"] -- "Core JWT" --> AL
```

| Container | Technology | Owns | Talks to |
|---|---|---|---|
| **`al`** | Erlang/OTP 27, Nova, PostgreSQL | Participants and accounts, energy roles, meter readings, operations, the policy, AVERi purchases and retirements, the **double-entry journal**, reconciliation, events (outbox, CloudEvents), idempotency, the audit log | The gateway; Averato Payments; is called by the portal, the business units, the Investment Platform and the meter gateway |
| **`aver-gateway`** | Node 22, æternity SDK 15 | **All chain access:** system keys, the service accounts' keystore, building and submitting transactions, reading outcomes (also of generalized accounts), fee top-ups | The validators, the compiler; internal to the platform only |
| **Validators** `aver-v1..3` | æternity v7.3.0-averato.1 (our fork), Hyperchain, proof of stake | Averato Chain: blocks every 3 s, epochs of 100 | The Clock nodes, each other |
| **Clock** `aver-clock-1..3` | The same image, Bitcoin-NG proof of work at the smallest graph | Averato Clock: a block about every 30 s, the time and randomness for the Hyperchain | Each other |
| **Compiler** `aver-compiler` | aesophia_http v8.0.0 | Compiling Sophia contracts for the gateway | Nothing; localhost |

### 2.3 D21: Averato Chain and Averato Clock

```mermaid
flowchart TB
    subgraph clock["Averato Clock (network aver_clock)"]
        K1["clock-1"] --- K2["clock-2"] --- K3["clock-3"] --- K1
    end
    subgraph hc["Averato Chain (network aver), Hyperchain"]
        H1["validator 1<br/>(own staker key)"] --- H2["validator 2"] --- H3["validator 3"] --- H1
    end
    H1 & H2 & H3 -- "parent blocks: accepted when<br/>2 of 3 clock nodes agree" --> clock
```

- **Consensus:** æternity Hyperchain. Leaders come from stake; each epoch (100 blocks) is scheduled from the parent chain. Blocks every 3 s, with a 500 ms production window (required in 7.3).
- **Finality:** a transaction is **final** once it is in an epoch the validators finalized by vote (the gateway reads the election contract's `finalize_info`), or 30 blocks deep, whichever comes first.
- **What it survives, as tested in L1:**
  - **one validator down:** full rate;
  - **one clock node down:** full rate;
  - **two clock nodes down:** the chain pauses at the epoch boundary, and resumes without loss;
  - **isolation:** both chains run with no route out.
- **Partitions:**
  - **A cut-off validator stops producing:** our fork's `aec_hc_quorum` makes a validator produce blocks and holes only while another validator has answered a ping within 9 s (`hc_produce_min_live_peers: 1`). Any two validators keep the chain going.
  - **It rejoins in seconds:** it takes the majority's chain within 10 s of reconnecting (tested with cuts of 90 s, 2 min and 5½ min).
  - **Sync retries:** `aec_sync` restarts a failed fork-point search from the peer's current top.
- **Required node settings** (`chain/make_configs.py`):
  - `sync_allowed_height_from_top: 0`: æternity's default of 20 blocks left a node more than a minute behind on its own fork for good;
  - `single_outbound_per_group: false`: by default only one outbound peer per /16 network is dialled, which left two validators unconnected;
  - fixed addresses for trusted peers: a peer arriving from a new address is refused.
- **Watching it:** `chain/health.py` checks that every node is on the same top block and has live connections (`peer_count` alone is misleading).

### 2.4 D22: Contracts and roles

```mermaid
flowchart LR
    subgraph aver["AVER"]
        EM["EnergyMint"] -- "mint_energy / settle_burn<br/>(the only minter)" --> AT["AverToken"]
    end
    subgraph averi["AVERi"]
        AV["AveriToken"]
    end
    CA["CompanyAuth<br/>(a company's own Ethereum wallet)"]
    MS["MultisigAuth<br/>(Averato admin, 2 of 3)"]
    CA -. "authorizes the company's account" .-> AT
    MS -. "admin of" .-> AT & EM & AV
```

| Contract | Holds | Who may do what |
|---|---|---|
| **`AverToken`** | Balances, allowlist, agents' limits | **Registrar:** allows accounts, links agents to their owner. **Owner company:** sets its agents' limits. **Holder:** transfers (to allowlisted accounts, within limits). **`EnergyMint` only:** creates AVER (`mint_energy`) and destroys it (`settle_burn`, only in a transaction the holder signed). **Admin:** pause, roles. There is no approve, `transfer_from`, free mint or burn, bridge, or payable entrypoint. |
| **`EnergyMint`** | Producers (meter key, capacity), consumers (meter key, producer, debt), hourly production and matching | **Admin:** registers producers and consumers. **Attester** (the Ledger's meter gateway): submits readings, which must carry the meter's own signature. **Consumer:** settles its debt. Enforces: nothing beyond production, each (meter, hour) once, output within capacity, no deliveries while debt from an earlier cycle is open. |
| **`AveriToken`** | Balances per (investor, project), projects, allowlist | **Issuer** (the Ledger): issues against confirmed euros. **Book keeper:** retires for shares or a refund. **Registrar:** allows verified investors. **Admin:** projects, pause, roles. There is no transfer of any kind. |
| **`CompanyAuth`** | A company's Ethereum address and nonce | The company's wallet signs an EIP-191 text (`Averato AVER / Transaction: <hash> / Network: aver`), as MetaMask does. Lost wallet: the admin multisig sets a new one after Averato Payments confirms it. |
| **`MultisigAuth`** | Three keys, threshold 2 | Admin actions need 2 of 3 signatures. One key alone, the same key twice, an outside key or a replay is refused. |

### 2.5 D23: Accounts and who holds which key

| Account | Key held by | Signs |
|---|---|---|
| A company's or person's account | **Their own Ethereum wallet** (MetaMask, or a hardware wallet through it), via `CompanyAuth` | Their payments, settlements, agents' limits, refills of a producer's sales account |
| An agent, machine, service or pool | The gateway's keystore (mode 600) | Within the limits its owner signed (agents, machines), or under the policy (pools) |
| An investor (AVERi only) | The gateway's keystore; never allowed on `AverToken`, never funded | Nothing: AVERi moves only by the issuer and the book keeper |
| Registrar, attester, fee sponsor, AVERi issuer, book keeper | The gateway (system keys) | Their roles above |
| Averato admin | **Three named people** (decision D6 open; placeholder keys now), 2 of 3 | Registrations, prices on the chain, pauses, roles, key recovery |
| A meter | **The meter, or TechUpgrade's gateway beside it** (private key never leaves) | Its hourly readings (Ed25519 over blake2b-256) |
| Validators, Clock miners | Each node, its own key only | Blocks |

**Fees:** every account the Ledger uses keeps a little network coin (ANC), topped up from the fee sponsor. No participant ever buys or holds ANC knowingly. Fee sponsorship through `paying_for` replaces the top-ups later.

### 2.6 D24: Deployment

```mermaid
flowchart TB
    subgraph dgx1["DGX 1 (validator host 1), today"]
        V1["aver-v1, aver-v2, aver-v3"]
        K1["aver-clock-1, -2, -3"]
        CMP["aver-compiler"]
        GWD["aver-gateway"]
        ALD["al + PostgreSQL"]
        DEMO["payment demo :8135 (private network)"]
    end
    subgraph dgx2["DGX 2 (validator host 2), next"]
        V2["validator 2 + clock 2"]
    end
    subgraph dgx3["DGX 3: not available yet"]
        V3["validator 3 + clock 3"]
    end
    dgx1 <-- "private network only" --> dgx2
    dgx1 <-- "private network only" --> dgx3
    dgx2 <-- "private network only" --> dgx3
```

- **Today:** all six chain nodes run on DGX 1 in Docker (`aver-net`), with host ports bound to localhost: validators 21013, 22013, 24013; Clock 23013; compiler 3080.
- **Next:** validator 2 and clock 2 move to DGX 2 (waiting for an SSH login), and the third pair to DGX 3. Each node gets one fixed private-network address.
- **Recreating or upgrading nodes:** `chain/run_nodes.sh` does it one at a time, so the chain keeps two validators and two Clock nodes throughout.
- **Production deployment** of `al` and the gateway: a docker-compose service like the other units, after the v0.6 contracts are deployed on Averato Chain (waiting for VClaw). Averato Chain still holds the L1 test token, with the payment demo's AVER.

### 2.7 D25: Trust boundaries

| Boundary | Protection |
|---|---|
| Outside world ↔ the chain | **None connects:** no public chain, no Internet route; peers fixed, private network only. Only the gateway submits transactions. |
| Callers ↔ `al` | Core JWTs (HS256, shared secret; ES256/JWKS when Core has it); roles: `merchant.*`, `service.<unit>`, `service.meters`, `service.investment`, `service.payments`, `legal.vclaw`, `platform.admin`. Idempotency-Key on every POST. |
| `al` ↔ gateway | The gateway's bearer token; the gateway listens on the platform's internal network only |
| A company's AVER ↔ Averato | **Non-custodial:** only the company's wallet authorizes its account (R7). Averato's admin can only recover a lost key, 2 of 3, after Payments confirms the new wallet. |
| Meters ↔ the Ledger | Each reading is signed by the meter's own key; the chain verifies it; each (meter, hour) once |
| The two tokens | Separate contracts and keys; no conversion path exists |
| Personal data ↔ the chain | Only account addresses, amounts and opaque references go on the chain (R5). Names, purposes and the mapping to people stay in `al`'s database. Participants see each other by **full name** (D25, transparency), off the chain. |
| Euros ↔ AVER | Euros move only through Averato Payments, directly between the parties (non-custodial) |

## 3. Key flows

### 3.1 D26: Energy becomes AVER, and settling destroys it

```mermaid
sequenceDiagram
    participant PM as Producer's meter
    participant CM as Consumer's meter
    participant TU as TechUpgrade (service.meters)
    participant AL as al
    participant GW as aver-gateway
    participant EM as EnergyMint
    participant AT as AverToken
    PM->>TU: hour h: X µkWh, signed
    TU->>AL: POST /v1/meter-readings (production)
    AL->>GW: reading (checked: meter signature)
    GW->>EM: report_production(P, h, X, sig)
    CM->>TU: hour h: Y µkWh, signed
    TU->>AL: POST /v1/meter-readings (consumption)
    AL->>GW: reading
    GW->>EM: report_consumption(C, h, Y, sig)
    EM->>AT: mint_energy(P, m = min(Y, unmatched X))
    Note over EM: C's debt += m
    GW-->>AL: outcome, events (Mint, Delivered)
    Note over AL: at finality: journal P +m, aver.issued -m,<br/>energy.debt:C +m
    Note over AL,AT: later: C sells goods, earns AVER
    AL->>GW: settle (C's wallet signs)
    GW->>EM: settle(amount)
    EM->>AT: settle_burn(C, amount)
```

**Invariants:** at every block, the token's supply = `EnergyMint` minted − settled = −journal(`aver.issued`) = the sum of the consumers' open debt.

### 3.2 D27: A company pays with its own wallet

```mermaid
sequenceDiagram
    participant U as Company user (portal)
    participant W as Wallet (MetaMask)
    participant AL as al
    participant GW as aver-gateway
    participant CH as Averato Chain
    U->>AL: POST /v1/transfers
    AL->>GW: prepare
    GW-->>AL: text to sign
    AL-->>U: 202 awaiting_signature + text
    U->>W: personal_sign(text)
    W-->>U: signature
    U->>AL: POST /v1/operations/{id}/signature
    AL->>GW: signature
    GW->>CH: generalized-account transaction (CompanyAuth checks the signature)
    GW-->>AL: outcome (from the node by hash)
    Note over AL: al_follower: at finality the journal<br/>and ledger.transfer.final, in one transaction
```

An agent's payment skips the wallet: the gateway signs with the agent's key, and `AverToken` enforces the limits its company signed.

### 3.3 D28: A reward from a funded pool (the policy)

1. **Funding:** a food producer buys AVER and funds `pool.geogame` with an ordinary signed transfer. **Pools create nothing.**
2. **The rule:** an admin publishes a versioned rule, `geogame.relay_finished`: credit 0.2 AVER from `pool.geogame`, persons only, at most 0.5 per day per player, a monthly budget, source `geogame`. Rules may not refer to money (R1).
3. **The credit:** GeoGame calls `POST /v1/credits`. One locked transaction checks:
   - the rule is in force and GeoGame is its source;
   - the player is eligible;
   - the daily and monthly limits, and the monthly budget;
   - the pool's balance;
   - the business event (`source_ref`) was not paid before.
4. **Payment:** the pool's key pays at once. A failed payment releases the event for a retry.

### 3.4 D29: Buying AVER from a producer and selling it back (*built and tested, not in production*, spec §7a)

1. **The order:** a buyer orders X AVER from a producer at the published price, below the market price of a kWh (D15). The reference price source is D16, open.
2. **The euros:** Averato Payments requests them, to the producer's own account.
3. **Release:** once paid, the producer's **sales account** (its agent, limits signed by the producer) releases X AVER to the buyer.
4. **Selling back:** at the same price (D17). The seller's AVER waits in escrow (D18, open) until the producer's euros are confirmed.

This waits for D16, D18 and VClaw's opinion on licensing (MiCA, AML).

### 3.5 D30: AVERi, from investing to the book of partners

```mermaid
sequenceDiagram
    participant I as Investor
    participant AIP as Investment Platform
    participant AL as al
    participant PAY as Averato Payments
    participant D as Project company (ДПК)
    participant GW as gateway / AveriToken
    participant V as VClaw
    I->>AIP: invest_sign (€ amount)
    AIP->>AL: investor account (aip:investor), verified; POST /v1/averi/purchases
    Note over AL: µAVERi = kWh = € / price (admin-set, locked when ordered)
    AL->>PAY: payment request (averi_investment, no payer, payee = ДПК)
    PAY-->>AL: request, pay_to
    AL-->>AIP: order, where to pay
    I->>D: bank transfer
    D->>PAY: confirm receipt
    PAY-->>AL: event payment_request.manually_confirmed (feed)
    AL->>GW: issue(investor, project, amount)
    AIP->>AL: watches the order: issued
    AIP->>AIP: invest_paid (investment active)
    V->>AIP: issue_close
    AIP->>AL: retire per partner (book_ref = slug/investment), cancel unpaid orders
    AL->>GW: retire(investor, project, amount, "shares")
```

**Invariants:**
- AVERi's supply = issued − retired = −journal(`averi.issued:*`);
- each payment issues once;
- each book entry retires once;
- an order is priced once, when made;
- a failed retirement keeps the issue open, so the books never differ.

## 4. Data

**`al`'s database** (migrations `0001`–`0004`):

| Group | Tables |
|---|---|
| Participants | `participants` (types: company, person, agent, machine, service, pool, investor) |
| Chain work | `operations` (awaiting_signature → submitted → included → final / failed), `meter_readings`, `reconciliations` |
| Policy | `policy_rules` (append-only versions), `rule_applications` |
| AVERi | `kwh_prices` (append-only), `averi_projects`, `averi_investors`, `averi_purchases`, `averi_retirements` |
| Platform | `outbox`, `webhook_subscriptions`, `dead_letters`, `idempotency`, `audit_log` (hash-chained), `feed_positions` |

**The journal** (`journal`, append-only, written only from the chain's own events at finality; each operation's lines sum to zero):

| Ledger account | Meaning |
|---|---|
| `ak_…` | A participant's AVER |
| `aver.issued` | Minus all AVER in existence |
| `energy.debt:ak_…`, `energy.delivered` | A consumer's open kWh debt, and its counterpart |
| `averi:ak_…:<project>` | An investor's AVERi for a project |
| `averi.issued:<project>` | Minus the project's outstanding AVERi |

**Reconciliation** (`POST /v1/admin/reconciliation/run`, on demand; the daily schedule is still to add) compares:
- every participant's final balance and every consumer's debt against the chain;
- −`aver.issued` against `AverToken`'s supply;
- AVERi's books against `AveriToken`;
- the contracts' own invariants.

Accounts with operations still in flight are listed, not compared. A difference raises `ledger.reconciliation.failed`; nothing is corrected automatically.

## 5. Interfaces

| Interface | Contract |
|---|---|
| Ledger API v1 | `averato_ledger/README.md` (endpoint table); RFC 9457 errors; amounts in integer µAVER |
| Ledger events | CloudEvents through the outbox: `ledger.account.created`, `ledger.energy.reading.final`, `ledger.transfer.final`, `ledger.settlement.final`, `ledger.credit.final`, `ledger.charge.final`, `ledger.limits.final`, `ledger.averi_issue.final`, `ledger.averi_retire.final`, `ledger.operation.failed`, `ledger.operation.expired`, `ledger.chain.halted`, `ledger.chain.resumed`, `ledger.policy.changed`, `ledger.budget.exhausted`, `ledger.kwh_price.set`, `ledger.reconciliation.failed` |
| Meter readings | [AVER_METER_READINGS.md](AVER_METER_READINGS.md), `aver-meter-readings/1`, sent to TechUpgrade (dev channel topic #9) |
| TechUpgrade (meter gateway, relays, monitoring) | [TECHUPGRADE_AVER_GUIDE.md](TECHUPGRADE_AVER_GUIDE.md): `service.meters` (readings, their results, blocked consumers), `service.monitoring` (health events, `/v1/monitoring/status`) |
| Averato Payments | Payment requests of kind `averi_investment` (no payer party); the event feed `GET /v1/events` as `service.ledger` |
| Investment Platform | `aip_ledger`: orders, cancellations, retirements as `service.investment`; activation when the order is issued |
| Gateway (internal) | `averato_ledger/gateway/src/server.mjs` |

## 6. Status

| Part | Status |
|---|---|
| Averato Chain and Clock, 3 + 3 nodes, isolated; our æternity fork with the partition fixes | **Running** on DGX 1; DGX 2 and 3 to come |
| `AverToken` (L1 version) and the payment demo | **Running** on Averato Chain |
| `AverToken` v0.6, `EnergyMint`, `AveriToken`, `CompanyAuth`, `MultisigAuth` | **Built and tested** on the development node (23 contract tests); deployed on Averato Chain after VClaw |
| `al`, the gateway, the policy, AVERi with Payments and the Investment Platform | **Built and tested:** 19 Ledger end-to-end, 8 gateway, 17 Payments, 62 Investment Platform tests |
| The Producer desk and portal pages (L3) | **Specified** ([AVERATO_PRODUCER_DESK.md](AVERATO_PRODUCER_DESK.md)) |
| Buying from and selling back to producers | **Built and tested** (`AverEscrow`, the Ledger's exchange, `buy_from_a_producer_and_sell_back`); not in use in production: its euro side, Averato Payments, is not live (spec §7a) |
| Signed meter readings from TechUpgrade | **Contract sent** (topic #9) |
| AI work paid in AVER (L4); partners as validators (L5) | **Outlined** in the spec |

**Open decisions:**

| # | Open |
|---|---|
| D6 | Holders of the admin keys |
| D16 | The reference price of a kWh (an admin sets it meanwhile) |
| D18 | Escrow for sales back |
| D21 | Passing on or selling back AVERi |
| D22 | In what investors' returns are paid |
| VClaw | Classification, licences, AML, VAT, GeoGame, terms, GDPR |

## 7. Principles

1. **Value has one source.** AVER is created only by metered energy and AVERi only by euros that reached a project's company. Each is destroyed only by its settling event. There is no administrator's mint.
2. **The chain is the truth, the journal its mirror.** The journal is written only from the chain's own events at finality, and reconciliation proves they agree.
3. **Non-custodial.** A company's AVER moves only with its own wallet. Euros move directly between the parties, through Averato Payments.
4. **Isolated.** No public chain, no Internet route; peers fixed on the private network.
5. **Nothing personal on the chain.** Addresses, amounts and opaque references only.
6. **Each service owns its data,** as in the main architecture (CON-06). The Ledger learns about payments from Payments' events and about investments from the Investment Platform's calls.
7. **Every change is idempotent and audited:** an Idempotency-Key on every POST, a business event paid once, a book entry retired once, a hash-chained audit log.
