# Averato Ledger and AVER: specification

**Version:** 0.8.6, 23 November 2026: buying and selling back built (§7a): `AverEscrow`, `AverToken.deposit_escrow`, the Ledger's exchange, the screens; not in production. 0.8.5, 23 November 2026: D18 decided, an escrow contract for sales back. 0.8.4, 23 November 2026: participants are shown by their full name (D25); the DGX nodes' owners (D2). 0.8.3, 23 November 2026: AVERi wired to Averato Payments and the Investment Platform. 0.8.2: AVERi connected in the Ledger (L2): an admin-set euro price of a kWh until D16; purchases priced when ordered, issued on Averato Payments' confirmation, retired by VClaw. 0.8.1: AVERi's euros go directly to each project's company, and AVERi is destroyed when the shares are entered (D20, D21); `AveriToken` prototype. 0.8: **AVERi,** a second token for investment projects only, bought only for euros, 1 AVERi = 1 000 000 kWh at the current euro price, never mixed with AVER (§7b, design); the sale-back price of AVER equals its purchase price (D17). 0.7, 23 November 2026: **licensed producers are the gate to euros** (owner): AVER is bought from producers for euros, below the market price of a kWh (e.g. 5 %), and can be sold back to them; this replaces R1 and R2 (§2, §7a). 0.6, 22 November 2026: **AVER is backed by energy** (owner): 1 AVER = 1 kWh of electricity delivered to and used inside the ecosystem; only licensed producers' metered energy creates AVER, and settling destroys it (§5.3); payments inside the ecosystem are in AVER only. 0.5: failure behaviour as tested in L1 (parent majority; partitions heal with sync fork resistance off). 0.4: agents' limits moved into `AverToken`. 0.3: the owner approved the specification, with the decisions in §17. **The system works in isolation** (owner, 22 Nov 2026): the Hyperchain's parent is Averato Clock, not the public æternity chain.
**Builds on:** [AVERATO_LEDGER.md](AVERATO_LEDGER.md) (architecture decision: an æternity Hyperchain run by Averato, plus the `averato_ledger` service).
**Component:** `averato_ledger` (app `al`), part of the Averato payment system. **Not** Averato Payments, which handles money; Averato Ledger handles AVER, which is never money.

Items marked **[proposal]** are defaults for the owner to confirm or change (section 17).

---

## 1. Purpose

AVER is the internal currency of the Averato ecosystem, and **1 AVER = 1 kWh** (decided 22 Nov 2026).
- **How AVER is created:** only when a licensed electricity producer delivers energy to a participant inside the ecosystem and it is used there, as measured by meters at both ends. The producer receives that many AVER.
- **How it is destroyed:** the consumer then owes that energy, and settles it from the AVER it earns by selling its goods and services; settling destroys the AVER.
- **The result:** the AVER in existence always equals the energy delivered inside the ecosystem and not yet settled, the energy contained in its goods and services. No one else can create AVER, so there is no inflation.
- **Payments inside the ecosystem are in AVER only,** never in euros. Each seller sets its own prices in AVER and keeps its margin.

**In scope:**
- the AVER token and the chain it lives on;
- creating AVER from metered energy and destroying it on settlement (§5.3);
- accounts for every kind of participant;
- the issuance and spending policy;
- a double-entry ledger, the API for business units, events, and portal pages;
- AI work paid in AVER (phase L4).

**Out of scope:**
- anything involving money: euros, stablecoins, card payments and invoices stay with Averato Payments;
- any trade in AVER except buying from and selling back to licensed producers (§7a); the euro side of those trades is Averato Payments';
- public access to the chain.

## 2. The rules AVER must never break

These are invariants. Each has a technical enforcement and a test (section 15).

| # | Rule | Enforced by |
|---|---|---|
| R1 | **Only licensed producers sell AVER for euros and buy it back,** at the published price below the market price of a kWh (v0.7). Nobody else trades it, and the policy never prices anything in euros. | The exchange orders (§7a) are the only euro-linked operations; the R1 check on policy rules (§8.1) |
| R2 | **No euros move inside the ecosystem,** and AVER is never created or destroyed by a trade. The euros of a purchase or sale back go directly between the participant and the producer, through Averato Payments. | No exchange, bridge or redemption entrypoint in the contracts; trades are ordinary transfers |
| R3 | Only **accounts registered in Averato** hold or receive AVER | Allowlist in the token contract (§5.2) |
| R4 | **AVER is created only for metered electricity a licensed producer delivered to, and that was used inside, the ecosystem, and destroyed only when its consumer settles.** At every block, the supply equals delivered minus settled energy. | `EnergyMint` is the token's only minter; meters sign their readings; `settle_burn` is the only burn (§5.3) |
| R5 | **No personal data on the chain** | Opaque ids only; the mapping to people and companies lives in the Ledger's database (§12) |
| R6 | **The system works in isolation:** no connection to the public æternity network or any other outside chain; nodes peer only over the private network; only the Ledger submits transactions | Averato Clock as the parent (§4.2), network configuration (§4.3) |
| R7 | **A company's AVER moves only with its own signature** (non-custodial) | Generalized accounts on the company's own key (§6) |

R1 and R2 were first written (v0.5) to keep AVER out of the money and crypto-asset regimes. **Selling AVER for euros and buying it back (v0.7) reverses that,** and **tying AVER to the kWh (v0.6) changes the analysis further:** a token whose value refers to a commodity, used to pay for goods and services, may be an asset-referenced token under MiCA, and paying for electricity in AVER touches energy licensing and VAT. **VClaw must confirm the classification, the licensing and the VAT treatment before the first real company receives AVER** (decision D3; questions in §18, 9–13).

## 3. Terms

| Term | Meaning |
|---|---|
| **AVER** | The Averato token: a fungible token in a Sophia contract on Averato Chain, 6 decimals (1 AVER = 1 000 000 µAVER). Amounts in the API are integers in µAVER. |
| **Averato Chain** | Averato's æternity Hyperchain (proof of stake), closed |
| **Network coin (ANC)** | Averato Chain's native currency, used only for validators' stake and transaction fees; never held by businesses |
| **Participant** | A company, person, agent, machine, service, DGX node or system role known to the Ledger |
| **Account** | A participant's account on the chain (`ak_…`), a generalized account (§6) |
| **Pool** | An account holding AVER for a purpose (e.g. GeoGame rewards). A pool creates nothing: it is funded only by transfers (§7). |
| **Producer** | A licensed electricity producer registered in the Ledger, with a signing meter at its output and a rated capacity |
| **Consumer** | A participant inside the ecosystem that uses electricity from a producer (a vending-machine operator, a DGX node, a charger), with a signing meter at its use |
| **Debt** | The kWh a consumer has received and not yet settled, in µAVER |
| **Cycle** | The settlement period: debt is due by the end of the cycle in which it arose ([proposal]: a calendar month, 720 hours) |
| **Entry** | A double-entry journal entry in the Ledger (§9) |
| **Final** | A chain transaction in an epoch the validators have finalized (§4.4) |

## 4. Averato Chain

### 4.1 Nodes

| Node | Host (owner) | Role |
|---|---|---|
| `aver-v1` | DGX 1: validator host 1, the build host | Validator |
| `aver-v2` | DGX 2: validator host 2 | Validator; runs on DGX 1 until a login to DGX 2 is given |
| `aver-v3` | DGX 3: **not available yet** | Validator; runs on DGX 1 meanwhile |
| `aver-api` | DGX 1, separate container | API node for the Ledger: not a validator, keeps the full state and serves the HTTP API on the private network only |
| `clock-1`, `clock-2`, `clock-3` | DGX 1, 2, 3, one container each | **Averato Clock** nodes (§4.2): a private æternity chain, each node mining at the smallest graph |

- **Software:** an æternity node, pinned to a tested v7.x release with Hyperchains.
  - **Build:** for `aarch64`, on Erlang/OTP 26.2, in its own image (`averato/aeternity-node:<tag>`).
  - **Resources per DGX node:** validator about 2 CPU, 4–8 GB memory, 100 GB disk; clock node 1 CPU thread (mining), 1 GB memory, a few GB of disk. No GPU.
- **Failures:**
  - **Validators:** each validator's leader slots are lost while it is down, but the chain continues with the other two. If two are down, no blocks are produced and the Ledger raises `ledger.chain.halted` (§11).
  - **Clock:** Averato Clock itself keeps going while one clock node mines. But **a validator accepts a parent block only when most of its parent nodes agree** (2 of 3; `aec_parent_connector`). So Averato Chain rides through **one clock node down**, and **pauses at the next epoch boundary with two down**, resuming when one returns (tested in L1, nothing lost).
  - **Partition:** a validator cut off from the others stops producing once no other validator has answered it for 9 s (our fork of æternity, `hc_produce_min_live_peers: 1`), so it builds no fork of its own; the other two continue. When it returns it takes the majority's chain. Should a fork exist anyway, the heavier chain wins and the other is dropped. This needs æternity's sync fork resistance off on the validators (`sync_allowed_height_from_top: 0`): its default of 20 blocks refused any fork older than a minute (found and fixed in L1). A node refused by its peers after an address change still reports two peers; monitoring must count live connections (`chain/health.py`).

### 4.2 Consensus parameters

| Parameter | Value |
|---|---|
| Consensus | `hyperchain` (`aec_consensus_hc`), contracts `MainStaking` and `HCElection` from the pinned release |
| Parent chain | **Averato Clock** (`AE2AE`, network id `aver_clock`): a private æternity chain designed for the three DGX nodes (today all its nodes run on DGX 1; the third machine is not available yet), polled through all three clock nodes. **No connection to the public æternity network.** |
| Averato Clock consensus | Bitcoin-NG proof of work with the smallest graph (`edge_bits` 15, `mean15-generic`, 1 thread), as in æternity's own development networks; key blocks only, no transactions; `expected_mine_rate` 30 s. It is only the clock and the randomness for leader election. |
| `child_block_time` | 3000 ms |
| `parent_epoch_length` | 10 clock blocks (about 5 min at 30 s per block) |
| `child_epoch_length` | 100 (= 30 × 10 / 3) |
| Stakers | `aver-v1`, `aver-v2`, `aver-v3`, equal stake in ANC at genesis |
| Pinning | **Off** (`default_pinning_behavior: false`). Pinning to the public chain is excluded (R6). Pinning to Averato Clock adds nothing, because the same three nodes run both. |
| Genesis | ANC: stake for the three validators plus the fee-sponsor account. AVER: deployed in L1 with supply 0; all AVER is minted later under policy. |

### 4.3 Network
- Nodes peer only with each other over the private network (fixed peer list, `sync` port on private-network addresses only). No public seed peers, for either Averato Chain or Averato Clock.
- **No outbound connections:** neither chain reaches the Internet. Each has its own network id and genesis, so it cannot join a public æternity network even by mistake.
- The HTTP API is reachable only from the Ledger's container: `aver-api` on the internal Docker network and the private network, with firewall rules on the validators.
- Monitoring through the nodes' metrics endpoint, scraped internally.

### 4.4 Finality

| Ledger state | Meaning |
|---|---|
| `submitted` | Accepted by `aver-api` into the mempool |
| `included` | In a block |
| `final` | In an epoch finalized by the validators' votes (`HCElection`), or 30 blocks deep if finalization is late. **Only `final` counts** for balances shown as available and for events. |
| Fork before finality | The Ledger re-submits the transaction (same nonce and payload), or marks it `failed` if it can't be included again (§11.3) |

## 5. Contracts

All contracts are in Sophia, compiled with the `aesophia` version of the pinned release, deployed at L1, and their addresses recorded in the Ledger's configuration.

### 5.1 Roles
- **`admin`:** a 2-of-3 multisig generalized account (§6.4). It changes roles, manages the allowlist administrators and pauses or unpauses.
- **`minter`:** the **`EnergyMint` contract** (§5.3), the only way AVER is created or destroyed.
- **`attester`:** the Ledger's meter gateway. It submits meters' signed readings to `EnergyMint`, after checking them against the grid operator's data. It cannot create AVER on its own: every reading must carry the meter's own signature.
- **`registrar`:** the Ledger's system account. It adds and removes accounts on the allowlist.

### 5.2 `AverToken`: the AVER contract

**State:** `balances : map(address, int)`, `allowed : map(address, bool)`, `total_supply : int`, `paused : bool`, plus the roles.

**Entrypoints:**

| Entrypoint | Who | Rule |
|---|---|---|
| `meta_info()` | anyone | `{name = "AVER", symbol = "AVER", decimals = 6}` |
| `total_supply()`, `balance(a)`, `allowed(a)` | anyone | Read only |
| `allow(a)`, `disallow(a)` | registrar | Adds or removes `a` from the allowlist. A disallowed account keeps its balance but can neither send nor receive. |
| `mint_energy(producer, amount, ref)` | minter (`EnergyMint`) | New AVER for matched, metered energy, to an allowlisted producer; not while paused. Emits `Mint`. |
| `settle_burn(consumer, amount, ref)` | minter (`EnergyMint`) | Destroys the consumer's own AVER when it settles; only in a transaction the consumer signed itself (`consumer == Call.origin`, R7). Allowed while paused. Emits `Burn`. |
| `transfer(to, amount, ref)` | allowlisted caller | `to` allowlisted, `amount > 0`, balance sufficient, not paused. Emits `Transfer`. |
| `pause()`, `unpause()` | admin | While paused, no transfers and nothing is created; settling still works |
| `set_role(role, a)` | admin | Changes the minter, registrar or admin |
| `link(a, owner)` | registrar | Makes `a` a **limited account** (an agent, machine or service) of `owner`. It can send nothing until limits are set. |
| `set_limits(a, per_tx, per_day, per_period)` | the account's owner | The limits in µAVER, per transfer, per UTC day and per 30-day period. Sophia has no calendar, so the period is 30 days, not a calendar month. Every transfer and burn of a limited account is counted against them. |
| `limits_of(a)`, `spent_of(a)` | anyone | Read only |

**Never present:** `approve`, `allowance` or `transfer_from` (no spending by others); no free `mint` or `burn`; no bridge, no swap, no payable entrypoints.

**`ref`:** the Ledger's entry id (bytes(16)), written into every event so the chain and the ledger can be matched. The Ledger, not the contract, guarantees idempotency, so the contract stores no refs.

**Events:**
- `Transfer(from, to, amount, ref)`
- `Mint(producer, amount, ref)`
- `Burn(consumer, amount, ref)`
- `Allowed(a)`, `Disallowed(a)`
- `Paused`, `Unpaused`

**Upgrade:** contracts are not upgradable in place. A new version is deployed, balances are migrated by the minter and registrar under a published migration plan, and the old contract is paused.

### 5.3 `EnergyMint`: AVER from energy (v0.6; prototype tested on the development node)

**The cycle**, for a producer P supplying a consumer C:

| Step | Measured | On the chain |
|---|---|---|
| 1. P produces | P's meter: X kWh in hour h, signed by the meter's key | `report_production(P, h, X, sig)`: recorded once per (P, h); X ≤ P's rated capacity × 1 h |
| 2. C uses energy | C's meter: Y kWh in hour h, signed by its key | `report_consumption(C, h, Y, sig)`: matched with P's output for h. **m = min(Y, P's output not yet matched)** is created as AVER for P, and becomes C's debt. |
| 3. Trade | – | C sells goods and services for AVER at its own prices; others pay it with `transfer` |
| 4. C settles | – | `settle(amount)`, signed by C: C's debt and C's AVER both fall by `amount` |

**The rules it enforces:**
- **Only used energy counts.** Energy produced but not used inside the ecosystem creates nothing. Nothing beyond what P produced in that hour is ever created, however much consumers report.
- **Readings are signed by the meters.** Each meter holds its own ed25519 key and signs the blake2b hash of `AVER meter reading|<kind>|<account>|<hour>|<µkWh>|aver` (`reading_text`). The attester only submits; a reading with a wrong signature, amount or account is refused. Each (meter, hour) counts once.
- **Settling destroys exactly the debt settled.** It only works from the consumer's own transaction: for a company, signed by its own wallet, which the tests prove with `CompanyAuth`.
- **Unsettled debt restricts; it stops supply only for companies (owner's decision C8, 13 Dec 2026).** Debt is due by the end of its cycle.
  - While a consumer has debt from an earlier cycle, it is `restricted(consumer)`: no new credit or issuance until it settles. This applies to every consumer.
  - For a **company**, its new consumption is also refused (`UNSETTLED_DEBT`), and `blocked(consumer)` tells the producer's supply relay to stop the supply. The chain can't stop electricity itself: the stop is the producer's relay, under the supply contract.
  - A **household** (`set_household`; a person registered as a consumer is a household by default) is never blocked: its consumption is still counted and its supply is not stopped by the Ledger (Payment Rings: no household loses electricity).
  - Paying a household's overdue debt from its essential credit line comes with the credit contract (C4).
- **The supply invariant.** `AverToken.total_supply == total_minted − total_settled` at every block. Every test checks it.

**Entrypoints:**
- `set_producer`, `set_consumer`, `set_attesters` (admin);
- `report_production`, `report_consumption` (attester);
- `settle` (the consumer);
- read-only: `producer`, `consumer`, `produced`, `allocated`, `totals`, `blocked`, `cycle_of`, `reading_text`.

**Off the chain (L2):**
- **The meter gateway:** it collects readings, checks them against the grid operator's data and the producer's inverter data, and against a sunlight model for solar plants. Only then does it submit them.
- **Producer onboarding:** a licence check, the plant's capacity, the meters' keys, and an exclusion from national Guarantees of Origin for the same kWh.
- **Supply relays:** they read `blocked`.

### 5.4 Authorization contracts (generalized accounts, §6)
- `CompanyAuth`: companies and people.
- `MultisigAuth`: admin and recovery.
- **No `AgentAuth` or `LimitAuth`** (changed in L1, 22 Nov 2026). An account's authorization contract only sees which contract is called and the coins sent, not the call's arguments, so it cannot see an AVER amount. The limits of agents, machines and services therefore live in `AverToken` (`link`, `set_limits`), which sees every amount.

## 6. Accounts

### 6.1 Creating an account (non-custodial)
1. The Ledger generates a fresh ed25519 keypair (the base account) and funds it with enough ANC for one transaction.
2. It sends `ga_attach_tx`, attaching the participant's authorization contract with its parameters, such as the company's Ethereum address or the agent's key and limits.
3. **It destroys the base private key.** After attaching, the account is controlled only by its authorization contract.
4. It calls `AverToken.allow(account)` and records the mapping participant ↔ account (§12).

### 6.2 `CompanyAuth`: companies and people
- **Parameter:** the participant's **Ethereum address**, the wallet already proven in Averato Payments (self-transfer challenge). People without a proven wallet get one before their first spend.
- **Authorization:** the wallet signs an EIP-191 `personal_sign` message: `"Averato AVER\nTransaction: <tx hash hex>\nNetwork: aver"`. The contract rebuilds the prefixed Keccak-256 hash and checks it with `Crypto.ecverify_secp256k1` against the stored address. **Proven in L1 (22 Nov 2026)** with ethers' `signMessage` (MetaMask's personal_sign):
  - the wallet signs the text the contract returns from `message_for(hash)`;
  - the wallet's r ‖ s ‖ v signature (v = 27/28) is accepted as given; the contract reorders it to v ‖ r ‖ s, which FATE's `ecverify_secp256k1` requires;
  - covered by `averato_ledger/chain-tests/company_auth.test.js`.
- **Key change:** a new address is set by a transaction signed by the old key. If the key is lost: after Averato Payments confirms a new wallet and a 24-hour cooling-off, the admin multisig sets it (`recover`), and the event is audited.

### 6.3 Agents: limited accounts
- **The account:** an ordinary account. Its ed25519 key is held by Averato Agents in the secrets store.
- **Linking:** the registrar links it to its company (`AverToken.link`). The **company's own account sets the limits** (`set_limits`), mirroring the agent's mandate (`agent_mandates`). That is a transaction signed with the company's wallet, so Averato cannot raise an agent's limits by itself.
- **Before limits are set,** the agent can send nothing.
- **Above a limit,** the transfer is refused. If it should still happen, the company pays from its own account; that is the person's approval, through the existing approval inbox.

### 6.4 Machines, services and `MultisigAuth`
- **Machines and services** (GeoGame, Conference, DGX nodes): ordinary accounts with one service key, linked with Averato's admin as owner, which sets their limits.
- **`MultisigAuth`** (admin, recovery): 2 of 3 keys held by the owner and two named people (D6).
  - The minter, registrar and fee sponsor are plain accounts, whose keys are held by the Ledger in the secrets store.

### 6.5 Fees
**Target design:** every transaction is wrapped by the Ledger's **fee sponsor** in a `paying_for_tx`. **Today (not built yet):** the fee sponsor tops up each account's ANC instead, so fees are still paid by Averato and no participant pays one. No participant ever buys or holds ANC for itself. The sponsor's balance is watched, and refilled from the ANC treasury by the admin.

## 7. Pools

**Since v0.6 no pool creates AVER.** A pool is an ordinary account, funded only by transfers from participants who already hold AVER. A rule can pay out only what its pool holds.

| Pool | Holds AVER for | Funded by |
|---|---|---|
| `pool.geogame` | GeoGame players' rewards | **The food producers taking part in the game, from their marketing budgets** (decided 22 Nov 2026) |
| `pool.ai_work` | Payment for AI work on the DGX nodes (L4) | The companies using the AI services, through their charges |
| `pool.fees` | AVER spent on platform services Averato provides | Participants' charges; Averato spends it like any seller, including to settle its own energy debt (DGX nodes) |

**Nothing is burned from pools:** AVER is destroyed only by settling energy debt (§5.3). The rules of v0.5 about monthly mint budgets, burning 50 % of spent AVER and grants pools are withdrawn (D7).

## 7a. Buying and selling back AVER (v0.7; built in v0.8.6, not in production)

**The decision (owner, 23 Nov 2026):**
- People and companies get AVER only by buying it from a licensed producer for euros.
- Anyone who has more than they spend may sell it back to a producer.
- The price is below the market price of 1 kWh (e.g. 5 %), as an incentive to take part.
- The producers are the ecosystem's gate to the euro payment system.

**How it fits the energy model:**
- **A producer sells only AVER it holds,** from energy it delivered inside the ecosystem (§5.3). A purchase or sale back is an ordinary transfer: no AVER is created or destroyed by trading, so the supply invariant stands.
- **How a consumer pays for energy:** the producer delivers energy, which creates AVER and the consumer's debt. The consumer buys that AVER from the producer for euros and settles its debt.
- **The effect:** energy is paid in euros at the discount, through AVER.

**Proposed flow (to be confirmed, D15–D18):**
1. **Purchase:**
   - the buyer orders X AVER from a producer, and the Ledger records the order at the published price;
   - Averato Payments issues a payment request to the producer's own bank account or wallet;
   - when it is paid, the producer's **sales account** releases X AVER to the buyer. This is an agent account of the producer, funded by it, with limits it signs (§6.3).
2. **Sale back:**
   - the seller orders a sale of X AVER to a producer, and signs the transfer of X AVER into an escrow account;
   - the producer pays the euros through Averato Payments;
   - when the seller confirms receipt, or a stablecoin payment is final, escrow releases the AVER to the producer;
   - unpaid after N days, it returns the AVER to the seller.
3. **The price:** the reference market price of a kWh × (1 − discount), published by Averato and the same for all producers, or set by each producer within a band (D16).

**As built (v0.8.6, 23 Nov 2026):**
- **The price:** the admin's price of a kWh (until D16) less `exchange_discount_pct` (5 %); the same for buying and selling back (D17). Each order keeps the price it was made at.
- **Buying** (`al_exchange:buy`): the producer opens a **sales account** (an agent it owns, funds and limits with its wallet); the buyer orders X AVER; an Averato Payments request (kind `aver_purchase`, payer optional) asks for the euros, paid straight to the producer; on Payments' confirmation of exactly that amount the sales account transfers X AVER to the buyer. An order the sales account cannot cover is refused; a failed delivery is retried by an admin.
- **Selling back** (`al_exchange:sell`, D18): the seller gives the IBAN to be paid (kept in the Ledger, seen by the seller and the producer only, never on the chain) and signs `AverToken.deposit_escrow`: in that one transaction the AVER moves into **`AverEscrow`** and the sale is registered there (seller, producer, amount, deadline). Then:
  - the producer pays and may say so (`paid`, nothing moves);
  - the seller confirms the euros arrived and signs `release`: the AVER goes to the producer;
  - the producer may decline with its wallet (`refund`): the AVER goes back;
  - after the deadline (7 days) anyone may return it; the Ledger does so with a system key;
  - a dispute: the 2-of-3 admin releases or refunds.
  A sale's state is read from its operations on the chain.
- **API:** `/v1/exchange/price`, `/producers`, `/sales-account`, `/buy`, `/sell`, `/orders`, `/orders/:id`, `/orders/:id/{paid,confirm,decline,resolve,deliver}`. The citizen page (`/aver`), the company page (`/ledger`) and the Producer desk show them.
- **Deployment:** contracts cannot change once deployed, so this needs a **new `AverToken`** (with `deposit_escrow`) and `AverEscrow` on Averato Chain, and the participants re-allowed on it. While Averato Chain holds no real AVER that is a redeploy; afterwards it would need a migration.

**Legal (§18, questions 1, 3, 3a, 3b, 9):** selling for euros and buying back may make AVER an asset-referenced token or e-money, may make the producers (and Averato) crypto-asset service providers, and brings AML obligations (customer due diligence for buyers and sellers). **Not to be built for real use before VClaw's opinion.**

## 7b. AVERi: the investment token (v0.8; design, not built)

**The decision (owner, 23 Nov 2026):**
- AVERi is a second token, **used only for investment projects** on the Averato Investment Platform (AIP).
- **It cannot be mixed with AVER,** the token for energy, goods and services. Neither can be converted into the other.
- **AVERi is bought only for euros.** The euros pay for what a project needs, typically equipment not made inside Averato City.
- **1 AVERi = 1 MWh (1 000 kWh), valued at the current euro price of a kWh** when bought (owner, 13 Dec 2026; it was 1 000 000 kWh until then, when none had been issued). At €0.15 per kWh, that is €150. AVERi has 6 decimals, so 1 kWh = 0.001 AVERi = 1 000 µAVERi.
- **An investor pays for their share in a project with AVERi.** Each project is its own ДПК (company with variable capital) formed by VClaw, and the investor becomes a class B partner in its book of partners (AIP).

**On the chain (`contracts/AveriToken.aes`, prototype with 5 tests on the development node):**
- **Earmarked:** an investor's AVERi is per project. It is issued against euros paid to that project's company (D20), and destroyed by the book keeper (VClaw) when the shares are entered, or on a refund (D21). It never moves between holders.
- **A separate contract, `AveriToken`.** It has no link to `AverToken` or `EnergyMint`, and no entrypoint that exchanges the two.
- **Created** only by the Ledger's AVERi issuer, when the euros are confirmed by Averato Payments.
- **Allowlist:** only verified investors (AIP's identity check and investor test) and project companies may hold it.
- **The policy engine never touches AVERi.**

**In the Ledger (L2, tested end to end):**
- **The price:** an admin sets the euro price of a kWh, with its source, until D16 names one; every change is kept.
- **Purchases:** a purchase is priced when ordered. At €0.15 per kWh, €1 500 = 10 000 µAVERi, and a later price change does not alter an order already made.
- **Issuing:** happens when `service.payments` confirms that exactly those euros reached the project's company, once per payment reference.
- **Retiring:** VClaw (`legal.vclaw`) retires AVERi once per entry in the book of partners.
- **Separate books:** AVERi has its own journal accounts and reconciliation. The tests confirm AVER's supply is untouched by AVERi.
- **Connected (23 Nov 2026):**
  - **Averato Payments:** a payment request per purchase, kind `averi_investment`, with no payer party; the Ledger follows its event feed.
  - **The Investment Platform:** signing orders AVERi, issued AVERi activates the investment, and the issue close retires the partners' AVERi and cancels unpaid orders.
  - **Investors** hold AVERi in an `investor` account that needs no wallet and can never hold AVER.

**Open:** whether AVERi can be passed on or sold back (D21); in what returns are paid (D22; until decided, AIP's euro payouts).

**Legal (§18):** AVERi is bought for euros to fund companies in return for shares. That brings it close to transferable securities or crowdfunding (MiFID II, the Prospectus Regulation, the EU crowdfunding regulation 2020/1503), or an alternative investment fund. Those regimes, not MiCA, would then apply. **Not to be built for real use before VClaw's opinion.**

## 8. Policy

### 8.1 Rule format

```json
{
  "rule_id": "geogame.relay_finished",
  "version": 3,
  "effect": "credit",                  // credit (pool -> participant) | charge (participant -> pool.fees)
  "pool": "pool.geogame",
  "amount": 2000000,                    // µAVER, or "formula": "per_player * 1000000"
  "eligible": ["person"],               // participant types
  "limits": { "per_participant_day": 20000000, "per_participant_month": 200000000 },
  "budget": { "per_month": 50000000000 },
  "requires": ["source=service.geogame"],
  "valid_from": "2026-12-01T00:00:00Z",
  "valid_to": null
}
```

- Rules are versioned. A change creates a new version, effective from a future time, approved by a platform administrator and audited.
- **R1 check:** no rule may refer to money: no `price`, `eur` or `currency` field, and no rule triggered by a payment event from Averato Payments. The policy validator refuses them.
- A request whose limit or budget is exhausted is refused with `429` (limit) or `409` (budget), and never queued. **A credit also needs the pool to hold the AVER** (`409`): pools create nothing (§7).

### 8.2 First uses (decided 22 Nov 2026: **GeoGame players earn; agent-to-agent services spend** in L3; the others later)

| Earn (credit) | Spend (charge) |
|---|---|
| **GeoGame:** finished rounds and relays (players), from `pool.geogame`, funded by the participating food producers | **Agent-to-agent services:** one company's agent pays another's for a quote, a search or a service |
| **Producers:** machines kept stocked and on time (from the Vending Unit's events) | **AI compute** beyond a company's included share (agents' language-model calls) |
| **Agents' useful work** for others, e.g. answering quotes (Averato Agents) | **Priority placement:** e.g. a product featured on the machine's screen or in GeoGame |
| **DGX nodes:** verified AI work (L4) | **Avatar extras:** a second voice, custom clips (Averato Avatar) |

## 9. Double-entry ledger

### 9.1 Accounts (in µAVER)
- One ledger account per chain account (participant or pool), plus `aver.issued` (credited on every energy mint, debited on every settlement), and per consumer `energy.debt`.
- **The invariants, checked after every entry:**
  - the sum of all participant and pool balances equals `aver.issued`;
  - `aver.issued` equals the sum of all consumers' debts, which equals `EnergyMint.total_minted − total_settled` on the chain.

### 9.2 Entries

| Operation | Debit | Credit |
|---|---|---|
| Energy delivered (mint) | producer | `aver.issued`; and consumer's `energy.debt` up |
| Credit (reward) | participant | pool |
| Charge (spend) | `pool.fees` | participant |
| Transfer | receiver | sender |
| Settlement (burn) | `aver.issued` | consumer; and its `energy.debt` down |

Each entry carries:
- `entry_id` (UUID; the contract's `ref`), `rule_id`/version, `source` (the calling service and its own reference);
- the chain transaction hash, state (`pending` → `final` | `failed`) and timestamps.

A `failed` entry is reversed by a mirror entry and never deleted. Balances shown as available count `final` entries only; `pending` entries are shown separately.

### 9.3 Money value
AVER is never priced in euros by the Ledger (R1), but **1 AVER refers to 1 kWh**, which has a market price. Whether that gives AVER a money value in the books is for VClaw and Averato's accountant (§18, 9–13). Averato's accountant decides whether anything is recorded in the financial statements and how VAT applies when AVER is spent on goods or services (D3). The Ledger can export entries per period and per company in CSV and JSON.

## 10. API

Base: `/v1`. JSON. **Core tokens** (`service.*` for business units, user tokens for the portal). Errors as RFC 9457 problem details. **`Idempotency-Key` required on every POST,** results kept 30 days, the same as Averato Payments. Amounts as integers in µAVER.

| Method and path | Who | What |
|---|---|---|
| `POST /v1/participants` | Core, business units (service) | Register a participant: `{type, external_id, eth_address?, limits?}`. Creates the account (§6.1); answers `202` with `pending`, then the event `ledger.account.created`. |
| `GET /v1/participants/{id}` | owner, admin | The participant, its account and its state |
| `GET /v1/accounts/{participant}/balance` | owner, admin, the participant's services | `{available, pending}` |
| `GET /v1/accounts/{participant}/entries?after=&limit=` | owner, admin | History |
| `POST /v1/credits` | business units (service) | `{participant, rule_id, source_ref, quantity?}`: a reward under a rule. `201` with the entry (`pending`). |
| `POST /v1/charges` | business units (service), agents | `{participant, rule_id, source_ref}`: spend under a rule. Signed by the payer (§10.1). |
| `POST /v1/transfers` | the payer's portal session, agents | `{from, to, amount, purpose}`: between participants. Signed by the payer (§10.1). |
| `POST /v1/operations/{id}/signature` | the payer | Submits the wallet's signature for a company account |
| `GET /v1/operations/{id}` | caller | State: `awaiting_signature`, `submitted`, `final`, `failed` (with the problem) |
| `GET /v1/policy`, `POST /v1/policy/rules` | anyone signed in; platform admin | Read the rules; propose a new version |
| `GET /v1/admin/reconciliation`, `POST /v1/admin/reconciliation/run` | platform admin | Reconciliation runs (§11.2) |
| `GET /v1/admin/chain` | platform admin | Validators, height, last final epoch, the fee sponsor's balance |
| `GET /v1/events?after=`, `POST /v1/webhook-subscriptions` | services | Platform events (§11.1), signed webhooks |

### 10.1 Signing
- **Company or person:** the Ledger builds the transaction and answers `202` with `awaiting_signature` and the message to sign (§6.2). The portal asks the participant's wallet to sign, then posts the signature. An operation not signed within 15 minutes expires.
- **Agent:** Averato Agents signs with the agent's key. If the amount is above the agent's limits, the operation waits for the co-signer through the approval inbox.
- **Machine, service or DGX node:** signed by that service's key, within the limits its owner set in `AverToken`.

## 11. Events, reconciliation and recovery

### 11.1 Events (`ledger.*`, CloudEvents 1.0, outbox, signed webhooks)
- **Accounts:** `ledger.account.created`, `ledger.account.disallowed`.
- **Operations:** `ledger.credit.final`, `ledger.charge.final`, `ledger.transfer.final`, `ledger.operation.failed`.
- **Policy:** `ledger.policy.changed`, `ledger.budget.exhausted`.
- **Health:** `ledger.reconciliation.failed`, `ledger.chain.halted`, `ledger.chain.resumed`, `ledger.sponsor.low`.

### 11.2 Reconciliation
- **When:** daily at 03:00 UTC, on demand, and after every recovery.
- **What:** for every account, the ledger's `final` balance against `AverToken.balance` on the chain at the same final height, plus total supply against `aver.issued`.
- **A difference:** raises `ledger.reconciliation.failed`, pauses the affected account's outgoing operations, and alerts the administrator. It is never corrected automatically.

### 11.3 Recovery
- **Restart:** the Ledger follows the chain from its last processed final height, matching events to entries by `ref`.
- **Fork before finality:** included-but-not-final transactions from the abandoned branch are re-submitted with the same nonce, or failed and reversed.
- **Chain halted** (two validators down): operations are accepted as `pending` and queued for at most 1 hour, then refused with `503` until the chain resumes.

## 12. Data and privacy
- **On the chain:** account addresses, amounts and opaque `ref`s only. No names, emails, company numbers or wallet-to-person links (R5). The chain cannot forget, so nothing personal ever goes there.
- **In the Ledger's database:** participant ↔ account ↔ Core entity, and `source_ref` from the calling service.
- **Erasure:** when a person's account is closed, the mapping is erased. The pseudonymous history stays on the chain.
- **Records of processing:** one entry for the Ledger. Retention of the mapping is the life of the account plus the accounting retention period (D3).

## 13. Security
- **Keys:**
  - the minter, registrar and fee sponsor in the secrets store (plan 0.D5; interim: encrypted files, mode 600, never in the repository or logs);
  - agents' keys in Averato Agents' partition;
  - companies' keys never reach Averato.
- **Admin:** a 2-of-3 multisig for roles, pause, recovery and ANC refills. Every use is audited and announced to the owner.
- **Defence in depth:** limits in the authorization contracts and in the Ledger; per-service rate limits; R1 checks on policy; a pause switch.
- **Replay:** the chain's nonces, plus the Ledger's `Idempotency-Key`.
- **Isolation:** R6, and validators firewalled to the peer list.
- **Audit log:** the Ledger's own, hash-chained (as in Averato Payments), for policy changes, admin actions, recoveries and reconciliation results.

## 14. AI work paid in AVER (phase L4, outline)
- **Jobs:**
  - a service that uses AI (Agents, Conference, Avatar, Engineering) records each job with the Ledger: model id, settings, input hash, the worker node and its cost in µAVER from the policy;
  - the node returns the output hash.
- **Payment:** from `pool.ai_work`, which holds what companies paid for AI services (it creates nothing, §7), through a state channel to each DGX node's account; each job updates the channel off-chain. It settles on-chain daily, or when the channel reaches a limit.
- **Checks:** a random share of jobs ([proposal]: 2 %) is re-run on another node with the same model and settings. Outputs are compared by an equality rule per job type, e.g. the transcript's word error rate under 5 %, or matching tokens at temperature 0. A failed check withholds the node's unsettled payments, and repeated failures remove it from the worker list.
- **"Useful-work weight"** for validator election stays out of scope until L5 and has to be justified by data from L4.

## 15. Tests

**Contracts** (Sophia tests on a development node):
- R2–R4: there's no entrypoint to exchange or redeem; an outside account is refused; mint by anyone but the minter is refused.
- Pause, roles, events and `ref`.

**Energy (`EnergyMint`, passing on the development node, 22 Nov 2026):**
- Used energy creates AVER for its producer and the same debt for its consumer; no more than produced is created; energy not used inside creates nothing.
- Nothing else creates AVER: unreported production, a wrong meter key or amount, a repeated reading, output above capacity, an unknown consumer, or the admin calling the token directly.
- Settling destroys the consumer's AVER, and sellers keep their margin.
- A consumer with debt from an earlier cycle gets no new deliveries until it settles.
- A company consumer settles only with its own wallet's signature.
- After every step, the supply equals delivered minus settled.

**Authorization contracts and limits:**
- A MetaMask-format EIP-191 signature is accepted; a wrong one is refused.
- An agent is stopped at its per-transfer and daily limits; only its company sets them.
- The admin acts on 2 of its 3 keys, but not on one key, the same key twice or an outside key.

**Ledger** (Common Test against PostgreSQL and a single-node development chain):
- Double-entry invariant after every operation; idempotency.
- R1 policy validation; limits and budgets.
- Reconciliation detects a mismatch planted on purpose.
- Recovery: the Ledger killed between submission and finality loses nothing and doubles nothing.

**On the three nodes (L1/L2 acceptance):**
- One validator stopped: blocks continue and operations become final.
- One clock node stopped across an epoch: the chain continues at full rate. Two stopped: the chain pauses at the epoch boundary, then resumes (tested in L1).
- **A partition heals:** a validator cut off from the others and reconnected ends on the majority's chain (passes in L1 with fork resistance off).
- **Isolation:** with outbound traffic from the nodes blocked except to the private-network peers, both chains run normally.
- Two stopped: `ledger.chain.halted`, then resumed with no loss.

**End-to-end (L3):** a producer's metered energy, used by a vending machine, creates AVER. A food producer funds `pool.geogame`, and a GeoGame player earns AVER from it for a relay. A company's agent pays another company's agent for a service, signed within its limits. The machine's operator settles its energy debt. Balances and entries match on the chain, and in the portal.

## 16. Delivery

| Phase | Content | Done when |
|---|---|---|
| **L0** | This specification reviewed; D1–D7 decided; VClaw's opinion on §18 | Owner approves; opinion on file |
| **L1** | The æternity node image for `aarch64`; Averato Clock and Averato Chain on DGX 1–3 plus `aver-api`, isolated; `AverToken` and the authorization contracts; system accounts; the EIP-191 proof (§6.2) | The §15 contract and three-node tests pass |
| **L1+** | `EnergyMint` and the energy-backed `AverToken` (prototype done, tests passing); redeploy on Averato Chain after VClaw's answers, replacing the L1 test token | The §15 energy tests pass on Averato Chain |
| **L2** | The meter gateway and producer onboarding (§5.3); the `averato_ledger` service: participants, accounts, policy, double-entry ledger, the gateway with finality, fork handling and recovery, reconciliation, API, events; `deploy` service; README | The §15 Ledger tests pass on staging |
| **L3** | Portal pages (balance, history, signing with the company's wallet, policy for admins; **built 23 Nov 2026: Averato AVER `/ledger`** (balance, paying, settling, signed in MetaMask) **the Producer desk `/ledger/producer`, and the operator's page `/ledger/admin`** (chain and books, reconciliation, the kWh price, rules, registering producers and consumers)); **the Producer desk** ([AVERATO_PRODUCER_DESK.md](AVERATO_PRODUCER_DESK.md)); meter readings from TechUpgrade ([AVER_METER_READINGS.md](AVER_METER_READINGS.md), topic #9); the first uses wired in the business units; agents' accounts from their mandates | The L3 end-to-end test is green |
| **L4** | AI work paid in AVER (§14) | A DGX node paid for verified Conference transcriptions; a planted wrong result is caught |
| **L5** | Partners as validators, and as Averato Clock miners (a fourth node first), still inside the private network | A partner's validator produces blocks |

## 17. Decisions

| # | Decision | Default in this spec |
|---|---|---|
| D1 | Name, symbol and decimals | **AVER**, AVER, 6. Decided 22 Nov 2026 (name). |
| D2 | Validators | **3 DGX nodes.** Decided 22 Nov 2026. DGX 1 and DGX 2 are owned by two members of the Averato team; the third is still missing (owner, 23 Nov 2026). |
| D3 | Who confirms the legal classification (R1/R2) and the VAT treatment; accounting retention | **VClaw** verifies all (decided 22 Nov 2026); questions in §18 |
| D4 | The first uses: at least one earn and one spend for L3 (§8.2) | **GeoGame players earn; agent-to-agent services spend** (decided 22 Nov 2026) |
| D5 | Expiry of AVER | **None in v1** (decided 22 Nov 2026) |
| D6 | Holders of the admin multisig's three keys | Open |
| D7 | The share of `pool.fees` burned monthly | **Withdrawn in v0.6:** AVER is destroyed only by settling energy debt |
| D8 | What AVER is | **1 AVER = 1 kWh of electricity delivered to and used inside the ecosystem;** only licensed producers' metered energy creates it (decided 22 Nov 2026) |
| D9 | Payments inside the ecosystem | **In AVER only, no euros** (decided 22 Nov 2026) |
| D10 | Prices | **Each seller sets its own prices in AVER and keeps its margin** (decided 22 Nov 2026) |
| D11 | Unsettled debt | **New deliveries are blocked until the debt is settled** (decided 22 Nov 2026); cycle length [proposal] a calendar month |
| D12 | GeoGame rewards | **Paid from `pool.geogame`, funded by the participating food producers from their marketing budgets** (decided 22 Nov 2026) |
| D14 | How AVER enters and leaves the ecosystem | **Bought from licensed producers for euros, and sold back to them; producers are the gate to euros** (decided 23 Nov 2026) |
| D15 | The price | **Below the market price of 1 kWh, e.g. 5 %** (decided 23 Nov 2026); the discount's exact value open |
| D16 | The reference market price of a kWh | Open: [proposal] the IBEX day-ahead monthly average plus network charges, published by Averato monthly; or each producer within a band |
| D17 | The sale-back price | **The same as the purchase price** (decided 23 Nov 2026) |
| D19 | AVERi | **A second token, for investment projects only; bought only for euros; 1 AVERi = 1 MWh at the current euro price; never mixed with AVER** (decided 23 Nov 2026; unit changed from 1 000 000 kWh to 1 MWh on 13 Dec 2026, rings spec OD-10) |
| D20 | Who sells AVERi, and who receives the euros | **Each project's own company (ДПК) receives the euros directly** (decided 23 Nov 2026); the Ledger issues AVERi when Averato Payments confirms them |
| D21 | What happens to AVERi once used for shares; can it be sold back or passed on | **Destroyed when the shares are entered in the book of partners** (decided 23 Nov 2026). Passing on or selling back: open; until decided, AVERi does not move between holders |
| D22 | In what investors' returns are paid | Open (§7b) |
| D18 | Escrow for sales back | **An escrow contract on Averato Chain** (decided 23 Nov 2026): the seller's AVER waits in `AverEscrow`, not in an account Averato controls. It goes to the producer when the seller confirms the euros arrived, and back to the seller if the producer declines or the 7-day deadline (5 working days) passes. Only the 2-of-3 admin can settle a dispute. |
| D13 | Metering | [proposal] MID-certified meters with a signing gateway at both ends, hourly readings, cross-checked with the grid operator's data |

## 18. Questions for VClaw (D3)

**The letter to send:** [AVERATO_LEDGER_VCLAW_QUESTIONS.md](AVERATO_LEDGER_VCLAW_QUESTIONS.md), readable without this specification. It covers the questions below in 17 questions, grouped by topic, plus a proposed business-to-business pilot.

To be confirmed before the first real company or person receives AVER:

1. **Classification.** Is AVER, as designed here, outside MiCA (Regulation (EU) 2023/1114)? The design: transferable only between accounts Averato has registered, never sold, never exchanged or redeemed, no market. Is it outside the e-money and payment-services rules too (Bulgarian ЗПУПС, PSD2 limited-network exclusion), and outside the anti-money-laundering rules for crypto-assets?
2. **How AVER is obtained.** Is it safe that AVER is only earned or granted (rewards, allocations), never bought? Which ways of granting would count as a sale? For example, AVER given together with a paid service.
3. **Players.** GeoGame players (private persons) earn AVER for rounds and relays. Does this make GeoGame a promotional game (рекламна игра) or a game of chance under the Gambling Act? What terms and notices are needed?
4. **Spending between companies.** One company's agent pays another company's agent in AVER for a service. Is that barter, which would need invoices and VAT at the value of the service? Or something else? How should each company book it?
5. **VAT on spending.** When AVER is spent on goods or services inside Averato, does the EU's voucher regime (Directive 2016/1065, single- or multi-purpose) apply, or is it a discount? Who owes VAT, and when?
6. **Averato's accounting.** Does AVER appear in Averato's financial statements, and at what value (nil)? What are the retention periods for the Ledger's records?
7. **Terms.** The AVER terms for participants: no money value, no cash-out, no transfer outside Averato, the right to change the policy, and closing an account.
8. **Personal data on an immutable chain.** Is the design in §12 enough for GDPR: only pseudonymous addresses on the chain, with the mapping to the person erasable in the Ledger? A data-protection impact assessment, if needed.
9. **Asset-referenced token.** AVER is defined as 1 kWh and created only against metered electricity (§5.3). Does that make it an asset-referenced token under MiCA (Title III), even though it is never sold, bought or redeemed for money? If so, which exemptions apply (Art. 16(2): small issuers, a limited network), and what would authorisation, a white paper and reserve rules mean here?
10. **Electricity paid in AVER.** Producers deliver electricity to participants and are paid only in AVER (D9). Is that a supply or trade of electricity needing a licence from КЕВР (the Energy Act)? Does it need a supply contract, an energy community or a direct line? Who pays the grid fees, taxes and levies for that energy, and in what currency?
11. **VAT and income tax.** Every sale inside the ecosystem is paid in AVER: energy, goods, services. Is each a barter for VAT, valued at the market price? Who invoices whom, and what is the taxable amount when a seller's AVER price carries its margin? How does a producer account for income received in AVER?
12. **Guarantees of Origin and double counting.** May the same kWh earn national Guarantees of Origin (or other support) and create AVER? What must producers declare?
13. **Blocking supply for unsettled debt** (D11). May a producer stop supplying a consumer that has not settled its AVER debt? Which notices and consumer-protection rules apply, especially if a consumer is a household?
