# Averato Ledger: architecture decision

**Version:** 0.1 (draft), 22 November 2026.
**Status:** architecture chosen. Token **AVER**, **3 DGX validators** (owner, 22 Nov 2026). Specification: [AVERATO_LEDGER_SPEC.md](AVERATO_LEDGER_SPEC.md).
**Not to be confused with** Averato Payments (`averato_payments`), the payment gateway for **money** (euros, EURC/USDC, cards). Averato Ledger handles **Averato tokens**, which are never money.

## 1. What the tokens are (owner's decision, 22 Nov 2026)

- **For internal use only,** inside the Averato ecosystem, for business actions between its participants.
- **Never sold, never exchanged for money,** never redeemable for cash. *(Changed on 23 Nov 2026, spec v0.7 §7a: licensed
  producers may sell AVER for euros and buy it back at the same price; nobody else trades it. Built and tested, not yet
  in use in production. This decision record keeps its original wording.)*
- **Earned or granted, never bought.** A company gets tokens by taking part (work done, services given, rewards, allocations), never by paying euros, not even bundled in a paid plan. Anything else would amount to selling them.
- **Held and moved only by accounts registered in Averato.** No outside account, exchange or market can hold them.

These rules keep the tokens out of the money and crypto-asset regimes (e-money, MiCA offers and trading, crypto-asset services), and the design enforces them technically (section 3). **A lawyer and the accountant must confirm** the classification, and the VAT treatment when tokens are spent on goods or services, before the first real company receives tokens.

## 2. Variants considered

| | Variant | Verdict |
|---|---|---|
| A | Token contract on the **public æternity mainnet** | **Rejected.** Anyone could hold and trade the token (exchanges, DEXes), so "never exchanged" could not be guaranteed. Fees in AE, a public dependency, and business activity visible to the world. |
| B | A **private æternity network** with its own mining (Bitcoin-NG / Cuckoo Cycle) or "on-demand" blocks | **Rejected.** Mining wastes the GPUs we need for AI; "on-demand" consensus is a development mode with one block producer. |
| C | **Our own æternity Hyperchain:** proof of stake, validators on our nodes, a closed network | **Chosen.** No mining, blocks every few seconds, validators chosen by on-chain contracts we control, smart contracts, sponsored fees, programmable accounts, state channels. Erlang, ISC licence. |
| D | **A database ledger only,** with no chain | **Rejected as the end state, kept as a layer.** Simplest, but no independent record of balances and no programmable accounts or channels for agents and AI work. Its double-entry ledger is part of C (section 3.4). |

## 3. The chosen architecture

```
 Business units, Agents, Portal                 (credit / charge / transfer, with Idempotency-Key)
                 |
         Averato Ledger service                 Erlang/Nova, OTP 27, PostgreSQL
   policy · double-entry ledger · accounts · chain gateway · reconciliation · events
                 |  (private network only; signs system transactions, sponsors all fees)
   +-------------+-------------+-------------+
   |             |             |             |
 Validator    Validator     Validator     API node           Averato Chain: an æternity Hyperchain
 (DGX 1)      (DGX 2)       (DGX 3)       (build host)       (æternity node, OTP 26 containers)
                 |
         reads its parent: Averato Clock, a private æternity chain on the same three
         DGX nodes (epochs and randomness only). No connection to any public chain.
```

### 3.1 Averato Chain (æternity Hyperchain)
- **Validators:** æternity nodes on the **FVLLMP DGX nodes** (ARM64; about 4 GB of memory and 100 GB of disk each, no GPU), in containers next to vLLM.
  - **At least 3, preferably 4,** so the chain survives one node failing.
  - **Later, partners as validators** (TechUpgrade, Venia, a city) for credibility beyond Averato.
- **A closed network:** nodes peer only over the private network, with no public API. Only Averato Ledger submits transactions. People and companies never talk to the chain directly.
- **Leader election:** the standard `MainStaking` / `HCElection` contracts, stake per validator.
- **Parent chain: Averato Clock,** a private æternity chain on the same three DGX nodes, used only for epoch timing and randomness. **The system works in isolation** (owner, 22 Nov 2026): no connection to the public æternity network. No pinning.
- **Block time:** 3 s. **Epoch:** matched to the parent's epoch, as Hyperchains require.
- **Version:** Hyperchains are beta (0.9) in æternity v7. We pin a tested release and upgrade deliberately.

### 3.2 Two units on the chain
1. **The network coin** (the chain's native currency): **only for validators' stake and transaction fees.**
   - Fixed supply at genesis, held by the Averato treasury and the validators.
   - **Businesses never hold it:** Averato pays every fee. Today the fee sponsor tops up the accounts' network coin;
     wrapping each transaction in a sponsored-fee (`paying_for`) transaction is designed (spec §6.5), not built yet.
2. **The Averato token: a Sophia contract** (fungible, AEX-9-style) with rules a native coin cannot have:
   - **Allowlist:** only accounts registered through Averato Ledger can hold or receive tokens.
   - **Mint and burn** only by the Ledger's minter, under the issuance policy.
   - **Transfers** only between allowlisted accounts. No allowances to outside spenders, no bridge.
   - **Optional expiry** of granted tokens (a policy choice).
   - **Pause** for incidents.

### 3.3 Accounts: programmable, and non-custodial for companies
Every participant gets an **æternity generalized account**, whose authorization rule is a small contract:
- **Companies and people:** authorized by their **existing Ethereum wallet key.** Sophia verifies secp256k1 signatures, so the wallets already proven in Averato Payments carry over with no new key. Averato doesn't hold their keys.
- **AI agents:** the **mandate becomes the account's rule:** limits per transaction, day and month, allowed counterparties, and a person's co-signature above a limit.
- **Machines and services** (a vending machine, GeoGame, a DGX node): narrow rules, e.g. "only pay out prizes up to N per day".
- **System accounts** (treasury, minter, fee sponsor): keys in Averato's secrets store, used only by the Ledger.

### 3.4 Averato Ledger service (`averato_ledger`)
A Nova application by the platform conventions (own database, migrations, Common Test, outbox events, Core tokens, audit, Idempotency-Key):
- **Policy:** which business actions earn or cost tokens, how many, for whom, and the limits. Versioned, with changes audited.
- **Double-entry general ledger:** an entry for every issue, earning, spend, transfer, expiry and burn. Accounts per participant and per pool (treasury, rewards, AI work, fees). This is what accounting and reports read.
- **Chain gateway:** builds, signs or sponsors, and submits transactions; follows blocks; treats an entry as final after N blocks; replays from a height after an outage.
- **Reconciliation:** the ledger's balances against the chain's, daily and on demand. Any difference is an alert.
- **API for business units:**
  - `POST /v1/credits` (grant or earn), `POST /v1/charges` (spend), `POST /v1/transfers` (between participants);
  - `GET /v1/accounts/{id}`, `GET /v1/entries`.
- **Platform events** (`ledger.*`), delivered by signed webhooks.
- **Portal pages:** balance and history per company and agent; the policy for administrators; validator health.

### 3.5 AI work paid in tokens (phase L4)
- **A job registry** (contract plus the Ledger) for useful AI work on the DGX nodes. Examples: the agents' language-model calls, Whisper and translation for Averato Conference, avatar rendering, Engineering Builder's supplier searches.
- **Metering through state channels** between the Ledger and each node: many small payments off-chain, settled on-chain per period.
- **Verification by random spot re-execution** on another node, with fixed model versions and settings. A node that cheats loses reputation and stake.
- **Later, if the data supports it:** verified AI work adds weight to a validator in a modified `MainStaking` contract ("proof of useful work" as weight, never in place of stake).

**AI work does not replace mining or stake.** Inference results cannot be checked cheaply or bit-for-bit, so they cannot secure the chain.

## 4. Phases

| Phase | Content | Done when |
|---|---|---|
| **L0** | Specification; the issuance policy for the first uses; legal and VAT confirmation of section 1 | Reviewed by the owner; legal opinion on file |
| **L1** | A private Hyperchain on 3 DGX nodes plus an API node; the Averato token contract with allowlist, mint, burn and pause; system accounts | Tokens minted and moved between allowlisted test accounts; an outside account is refused |
| **L2** | The `averato_ledger` service: policy, double-entry ledger, chain gateway with finality and replay, reconciliation, API, events; portal pages | Credits, charges and transfers from a test unit; the daily reconciliation is clean; a node killed mid-transaction loses nothing |
| **L3** | Generalized accounts: company accounts on their Ethereum keys, agent accounts with mandate limits; the first business uses (owner to choose, e.g. GeoGame prizes, agent-to-agent services, platform fees in tokens) | A company pays with its existing wallet key; an agent is stopped at its daily limit |
| **L4** | AI work paid in tokens: job registry, state channels, spot re-execution | A DGX node is paid for verified Conference transcriptions; a forged result is caught |
| **L5** | Partners as validators and clock miners, inside the private network; optional useful-work weight | A partner's validator produces blocks |

## 5. Decisions needed

1. ~~Name and symbol~~: **AVER** (decided 22 Nov 2026).
2. **The first business uses** for L3: what earns tokens and what they can be spent on.
3. ~~Number of DGX nodes~~: **3** (decided 22 Nov 2026).
4. **Who confirms the legal and VAT treatment** in section 1.
5. **Whether granted tokens expire.**

## 6. References
- æternity node: https://github.com/aeternity/aeternity (ISC licence); Hyperchains: `docs/hyperchains.md`, `apps/aecore/src/aec_consensus_hc.erl`, contracts `MainStaking.aes`, `HCElection.aes`; generalized accounts `apps/aega`; sponsored fees `aec_paying_for_tx.erl`; state channels `apps/aechannel`; secp256k1 verification in FATE (`verify_sig_secp256k1`).
- Averato Payments: `averato_payments/README.md`, SPEC §19 (agent payments). Wallets proven by self-transfer are reused in 3.3.
