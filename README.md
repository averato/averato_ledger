# Averato Ledger (`averato_ledger`): AVER on Averato Chain

AVER is the internal currency of the Averato ecosystem: **1 AVER = 1 kWh** of
electricity delivered to and used inside the ecosystem (spec v0.6). Only
licensed producers' metered energy creates it, settling destroys it, and it
is never sold or exchanged for money.
- **Design:** [docs/AVERATO_LEDGER.md](docs/AVERATO_LEDGER.md) (the architecture decision).
- **Specification:** [docs/AVERATO_LEDGER_SPEC.md](docs/AVERATO_LEDGER_SPEC.md).

This folder holds phase L1, the chain and its contracts, and the first slice of L2:
- **the Ledger service** (`apps/al`, Erlang, like the platform's other services);
- **aver-gateway** (`gateway/`, Node), its only way to the chain.

| Path | What |
|---|---|
| `contracts/AverToken.aes` | AVER (v0.6): allowlist, transfers, pause, roles, limits of agents/machines/services set by their owner. Created and destroyed only by `EnergyMint` |
| `contracts/EnergyMint.aes` | AVER from energy: producers and consumers with signing meters, hourly matching, consumers' debt, settlement, blocking until settled (spec §5.3) |
| `contracts/AveriToken.aes` | AVERi, the investment token (spec §7b): earmarked per project, issued against euros paid to the project's company, destroyed when the shares are entered in the book of partners; no transfers, no link to AVER |
| `contracts/deployed/AverToken.l1.aes` | The token as deployed on Averato Chain in L1 (pool minting), used by `bootstrap.mjs` and the demo until the v0.6 redeploy |
| `contracts/CompanyAuth.aes` | A company's account controlled by its own Ethereum wallet (MetaMask's personal_sign; the signature is reordered for FATE) |
| `contracts/MultisigAuth.aes` | Averato's admin account: 2 of 3 keys |
| `chain-tests/` | 23 tests of the contracts on a local development node (`npm test`): 5 for energy, 5 for AVERi |
| `chain/make_configs.py` | The node configurations of Averato Chain and Averato Clock, from the genesis |
| `chain/run_nodes.sh` | (Re)creates the six node containers, one at a time; also upgrades them to a new image |
| `chain/health.py` | Are all nodes on one chain and really connected? (exit 1 if not) |
| `chain/bootstrap.mjs` | Deploys AVER on Averato Chain: system accounts, admin multisig, AverToken, pools |

## The Ledger service (L2, first slice)

```
business units, portal  --JWT-->  al (8783)  --token-->  aver-gateway (8140)  -->  Averato Chain
meter gateway (service.meters)      |  PostgreSQL: participants, operations,       keys: registrar, attester,
                                    |  meter readings, journal, outbox, audit       fee sponsor, admin, service accounts
```

**`al`** (`apps/al`; API in `controllers/al_api.erl`, routes in `al_router.erl`):

| Endpoint | Who | What |
|---|---|---|
| `POST /v1/participants` | admin, services; a company for its own agents | A company or person, bound to its Ethereum wallet; an agent, machine, service or pool, on a key the gateway holds. Creates and registers the chain account. |
| `GET /v1/participants/{id}`, `/v1/accounts/{id}/balance`, `/entries` | the participant's company, services, admin | Balance from the journal (final only), outgoing pending, energy debt; journal lines |
| `POST /v1/energy/producers`, `/consumers` | admin | Registers a licensed producer (meter key, capacity) or a consumer (meter key, its producer) |
| `POST /v1/meter-readings` | `service.meters` only | A meter's signed hourly reading; the same (kind, meter, hour) is accepted once |
| `POST /v1/transfers`, `/settlements`, `/limits` | the payer's company, services | Signed at once for gateway-held keys (agents), else `202 awaiting_signature` with the text for the wallet |
| `POST /v1/operations/{id}/signature`, `/cancel`; `GET /v1/operations/{id}` | who started it | The wallet's EIP-191 signature |
| `GET /v1/policy`; `POST /v1/policy/rules` | anyone; admin | The rules in force; a new version of a rule. Rules never refer to money (R1). |
| `POST /v1/credits` | the rule's source service | A funded pool pays a participant for a business event (e.g. GeoGame relay). Checked: eligibility, daily and monthly limits, the monthly budget, the pool's balance, and each `source_ref` paid once. |
| `POST /v1/charges` | the participant's company, the rule's source | The participant pays the rule's beneficiary (e.g. an agent pays for a quote) |
| `GET /v1/kwh-price`; `POST /v1/admin/kwh-price` | anyone; admin | The euro price of a kWh and its source; every change kept (until D16 names a source) |
| `POST /v1/averi/projects` | admin | An investment project and its own company (ДПК) |
| `POST /v1/averi/investors` | `service.investment`, admin | An investor verified by the Investment Platform may hold AVERi |
| `POST /v1/averi/purchases`; `GET …/{id}` | `service.investment`, the investor's company, admin | Euros → µAVERi at the current price (1 AVERi = 1 MWh: 1 000 µAVERi per kWh), locked when ordered; pay to the project's company |
| `POST /v1/averi/purchases/{id}/paid` | `service.payments`, admin | The exact euros reached the project's company (once per payment): the AVERi is issued |
| `POST /v1/averi/retirements` | `legal.vclaw`, admin | The shares are entered in the book of partners (or refunded): the AVERi is destroyed, once per entry |
| `GET /v1/averi/holdings/{id}` | the investor's company, services, admin | AVERi per project |
| `POST /v1/averi/purchases/{id}/cancel` | `service.investment`, admin | An unpaid order (e.g. a lapsed subscription); its payment request is cancelled too |

**AVERi with the other services:**
- **Averato Payments** (`payments_url`):
  - each purchase creates a payment request, kind `averi_investment`, with no payer party, paid straight to the project's company (which needs a route for that income type);
  - `al_payments_follower` follows Payments' event feed, and `payment_request.paid` or `.manually_confirmed` issues the AVERi;
  - unset: purchases are marked paid by hand.
- **The Investment Platform** (`averato_investment`, `aip_ledger`):
  - signing an investment orders AVERi, for an AVERi-only `investor` account that needs no wallet;
  - issued AVERi activates the investment;
  - VClaw's issue close retires each partner's AVERi and cancels unpaid orders.
| `GET /v1/me/participants` | a company user | Its own company's participants (where the portal starts) |
| `GET /v1/producers/{id}/energy?from=&to=&step=hour\|day` | the producer's company, services, admin | Produced, delivered inside the ecosystem (matched, created AVER), unused; dates or hours (Producer desk) |
| `GET /v1/producers/{id}/meters` | same | The producer's and its consumers' meters: last hour, hours missing from the last two days |
| `GET /v1/producers/{id}/consumers` | same | Per consumer: delivered this cycle, debt, due date, status (settled, open, blocked), stop supply |
| `GET /v1/producers/{id}/exports/{energy\|movements}?format=csv\|json` | same | For the accountant |
| `POST /v1/webhook-subscriptions`, `DELETE …/{id}`, `POST …/{id}/rotate-secret` | anyone, for the events they may see | Signed webhooks (as Averato Payments) |
| `GET /v1/events` | per company, service, admin | `ledger.account.created`, `ledger.energy.reading.final`, `ledger.transfer.final`, `ledger.settlement.final`, `ledger.limits.final`, `ledger.operation.failed`, `ledger.reconciliation.failed` |
| `GET /v1/admin/chain`, `POST /v1/admin/reconciliation/run`, `GET /v1/admin/reconciliations`, `GET /v1/admin/audit/verify` | admin | Chain and journal side by side; reconciliation and its history; the audit chain |
| `GET /v1/admin/participants?type=&energy_role=&q=` | admin | Participants, for the operator |
| `GET /v1/accounts/{id}/activity` | as balances | Everything that happened, or still has to, to an account (docs/AVERATO_TRANSACTIONS_INTERFACE.md) |
| `GET /v1/monitoring/status` | `service.monitoring`, admin | Technical health for the operators: chain, open operations, last reconciliation, meters' lag, readings, outbox |

**TechUpgrade's feeds:** reading results (`ledger.energy.reading.final`, refused readings) carry the business unit `meters`, so `service.meters` sees them. Health events (`ledger.chain.halted`, `.resumed`, `ledger.reconciliation.failed`) carry `monitoring`. Neither sees payments.

- **When the journal is written:** only from the chain's own events, once a transaction is final (`al_follower` follows open operations). It is written in one database transaction with the event.
- **The double entry:**
  - `Mint`: the producer +, `aver.issued` −;
  - `Transfer`: payer −, payee +;
  - `Burn` (settlement): the consumer −, `aver.issued` +;
  - `Delivered`, `Settled`: the consumer's `energy.debt` up or down.
- **Recovery** (`al_follower`, spec §11.3):
  - an operation not signed within 16 minutes **expires**, releasing any rule application;
  - a transaction the chain no longer knows 15 minutes after submission (dropped, e.g. on an abandoned fork) **fails** with `NOT_ON_CHAIN`. Nothing is reversed: the journal is written only at finality;
  - a transaction in a block is never failed for being slow;
  - the height not moving for 2 minutes raises `ledger.chain.halted`, and moving again `ledger.chain.resumed`.

  Settings: `sign_expiry_s`, `lost_after_s`, `halt_after_s`, `halt_check_ms`.
- **Reconciliation** runs daily at 03:00 UTC (`al_recon_scheduler`, `recon_hour_utc`) and on demand. It checks `-aver.issued` = the token's supply, every final balance and every debt against the chain, and the chain's own invariant. Accounts with operations in flight are listed, not compared.
- **Purposes** ("Coffee beans, order 17") stay in the database. The chain only gets the operation id as its `ref` (R5).

**`aver-gateway`** (`gateway/`):
- **What it is:** an internal HTTP API for the Ledger, protected by a bearer token. It holds the system keys and the service accounts' keys (`GATEWAY_KEYSTORE`, mode 600).
- **What it does:**
  - creates company accounts, attaching CompanyAuth and forgetting the base key;
  - checks meters' signatures before sending readings;
  - prepares operations for wallets and submits them once signed;
  - reads every outcome from the node, including generalized accounts' calls;
  - tops up accounts' fee coin from the fee sponsor.
- **Deploying the v0.6 contracts:** `gateway/src/deploy.mjs` writes the gateway's system keys and deployment. It uses one admin key on a development node, or the 2-of-3 multisig on Averato Chain.
- **Final** (spec §4.4), whichever comes first:
  - the block is in an epoch the validators finalized by vote, read from the Hyperchain's election contract (`gateway/src/finality.mjs`, `contracts/vendor/HCElection.aes`);
  - or it is 30 blocks deep (`GATEWAY_FINAL_DEPTH`).

  The outcome says which (`final_by`: `epoch` or `depth`). A development node has no election contract, so only depth counts there.

**Tests:**
- `cd gateway && npm test`: 8 tests of the gateway over HTTP;
- `rebar3 ct`: 21 end-to-end cases, with a stand-in Averato Payments (requests and its event feed). The suite recreates `averato_ledger_test`, deploys fresh contracts on aver-devnet, starts a real gateway, and drives the API: wallets, meters, payments, settlement, an agent within its limits, reconciliation, events, the policy (a food producer funds GeoGame's pool, players earn from it, an agent pays a charge), and AVERi (the price, a project, a verified investor, purchases at a locked price, payment confirmed, VClaw retiring for shares, AVERi's books apart from AVER's).

Both need aver-devnet (127.0.0.1:3013) and aver-compiler (:3080).

**Not yet:**
- buying AVER from producers for euros and selling it back (spec §7a, v0.7: designed, waiting for decisions D16–D18 and VClaw);
- epoch finality and re-submission after a fork (§11.3);
- fee sponsorship through `paying_for` (accounts are topped up instead);
- the meter gateway's cross-check with grid-operator data;
- the portal pages (L3);
- a docker-compose service. Deployment waits for the v0.6 redeploy after VClaw.

## Deployment (containers)

**Images:**
- `ledger`: `Dockerfile` in this repository (Erlang/OTP 27, with the averato_pq NIF). Migrations apply on start, and the database is created if missing.
- `aver-gateway`: from github.com/averato/averato_gateway, Node 22, no keys in the image.

`deploy/compose.example.yml` starts both with PostgreSQL.

**Starting them,** once the v0.6 contracts are deployed on Averato Chain (after VClaw):

1. **Deploy the contracts** with `gateway/src/deploy.mjs`, into a folder of the host (mode 700). That writes `deployment.json` and `system-keys.json`; the gateway adds `keystore.json`. On Averato Chain use `AVER_ADMIN_MODE=multisig`, the genesis faucet as `AVER_FUNDER_KEY`, and `AVER_NODE_URL=http://127.0.0.1:21013`.
2. **In the environment** (an `.env` file beside the compose file, never committed):
   - `AVER_GATEWAY_HOME`: that folder;
   - `AVER_GATEWAY_TOKEN`: a long random secret, shared by the Ledger and the gateway;
   - optionally `LEDGER_PAYMENTS_URL` (default `http://payments:8781`; empty means purchases are marked paid by hand), `AVER_NODE_URL` (default `http://aver-v1:3013`), `GATEWAY_FINAL_DEPTH` (30).
3. **Start:** `docker compose --profile ledger up -d ledger aver-gateway`.

**Networks:** the gateway joins `aver-net`, the chain's Docker network (external), to reach the validators and the compiler. The portal reaches the Ledger at `LEDGER_API_BASE_URL` (default `http://ledger:8783`).

**Verified (23 Nov 2026):**
- both images build;
- the gateway container, with its keys mounted, answers `/health` and `/v1/chain` from a development node.

## How it runs (isolated, spec §4)

```
DGX n:   aver-clock-n   Averato Clock: a private æternity chain (network aver_clock), Bitcoin-NG
                        proof of work at the smallest graph (edge_bits 15, 1 thread), a block every
                        ~30 s; only the clock and randomness for Averato Chain
         aver-vn        Averato Chain validator (network aver): æternity Hyperchain, proof of stake,
                        a block every 3 s, an epoch of 100 blocks; holds only its own staker key
compiler aver-compiler  Averato's own Sophia compiler (aesophia_http v8.0.0), localhost only
```

- **Nothing connects to a public chain or the Internet.** Both chains use their own network ids; peers are fixed, on the private Docker network `aver-net` (later a private network between the machines).
- **Today all six nodes run on DGX 1** (validator host 1). Validator 2 and Clock 2 move to DGX 2 once there is a login.
- **Host ports**, bound to localhost only:
  - validators: 21013 (v1), 22013 (v2), 24013 (v3);
  - Clock 1: 23013;
  - compiler: 3080.
- **Secrets:** in `~/averato/aver-chain` (mode 700): the genesis economy, the validators' and Clocks' keys, `system-keys.json`. **Never in this repository.** `deployment.json` there holds the addresses.

## Building the chain from nothing

1. **Images**, both ARM64:
   - the node: `docker build -t averato/aeternity-node:v7.3.0-averato.1 .` in our fork (github.com/averato/averato_chain), branch `averato` (v7.3.0 plus Averato's two changes, below);
   - the compiler: `docker build -t averato/aesophia-http:v8.0.0 .` in `aeternity/aesophia_http` at v8.0.0.
2. **Compiler:** `docker run -d --name aver-compiler -p 127.0.0.1:3080:3080 averato/aesophia-http:v8.0.0`.
3. **Genesis** with æternity's Hyperchain starter kit (github.com/aeternity/hyperchain-starter-kit at f08a141) and our two changes, in averato_chain's `averato/patches/hyperchain-starter-kit-f08a141.patch`:
   - the compiler comes from `AVER_COMPILER_URL`;
   - `file://` contract sources are read locally.

   ```sh
   npm run dev init aver     # then in aver/init.yaml: childEpochLength 100, enablePinning false,
                             # parentChain: networkId aver_clock, nodeURL http://127.0.0.1:23013,
                             # contractSourcesPrefix file://<your clone of averato-chain>/
   AVER_COMPILER_URL=http://127.0.0.1:3080/ npm run dev retrieve-contracts aver
   AVER_COMPILER_URL=http://127.0.0.1:3080/ npm run dev gen-economy aver
   AVER_COMPILER_URL=http://127.0.0.1:3080/ npm run dev gen-node-conf aver
   # move aver/economy-unencrypted.yaml and aver/nodeConfig/* to ~/averato/aver-chain/genesis/
   ```
4. **Clock keys:** one miner key per Clock node in `clock-n/miner.json`.
5. **Configurations:**
   - first `python3 chain/make_configs.py`;
   - start the nodes once and collect each node's `GET /v3/peers/pubkey` into a JSON file;
   - then `python3 chain/make_configs.py --peers peers.json` and restart.
6. **Containers:** `chain/run_nodes.sh`. They run on `aver-net` with `--restart unless-stopped` and one data volume each; the validators also mount the genesis accounts and contracts.
7. **AVER:** `node chain/bootstrap.mjs`. It's resumable, and writes `deployment.json`.

## Payment demo (before L2/L3)

`AVER_HOME=~/averato/aver-chain node demo/server.mjs` serves the demo on `AVER_DEMO_LISTEN` (keep it on a private network). It shows two test companies on the live chain:
- **Test Company A** is bound to the visitor's MetaMask wallet and starts with 100 AVER from the grants pool;
- **Test Company B** is bound to a test wallet the demo holds.

What you can do:
- **A pays B:** MetaMask signs the message A's account contract asks for, and the chain checks the signature.
- **B pays back:** signed by B's test wallet.

What it stores: state and B's key in `$AVER_HOME/demo/` (mode 600), never in git.

Differences from the spec until L2: each company's account holds a little network coin for its own fees, instead of the fee sponsor paying.

## Tests

`cd chain-tests && npm install && npm test`. It runs against a development node (`aver-devnet`, 127.0.0.1:3013):
- `system.dev_mode: true`, `dev_mode.auto_emit_microblocks: true`;
- `hard_forks: {"1": 0, "7": 1}`;
- prefunded test accounts in `.devnet/` (not in git).

## Findings from L1 (22 November 2026)

- **Protocols:** æternity's JavaScript SDK (15.0.1) supports protocols up to 7 (Arcus), not the newest, 8 (Salus). Averato Chain runs 6 (Ceres), as the starter kit generates; the contract tests run on 7.
- **`child_block_production_time`** is mandatory in æternity 7.3, but the starter kit (April 2025) omits it. Without it the first slot's producer crashes on every attempt and the chain never starts. `make_configs.py` sets 500 ms.
- **MetaMask signatures:** FATE's `ecverify_secp256k1` takes v ‖ r ‖ s, while wallets give r ‖ s ‖ v. `CompanyAuth` reorders, so companies sign exactly as MetaMask does.
- **Agents' limits** cannot live in an account's authorization contract, which does not see a call's arguments. They live in `AverToken`.
- **Parent majority:** a validator accepts a parent block only when most of its parent nodes agree, 2 of 3 (`aec_parent_connector`). The chain therefore rides through **one Clock node down** (tested across an epoch at full rate), and **pauses with two down** until one returns (tested; nothing lost).
- **One validator down:** the chain continues at full rate, and the validator catches up when it returns (tested).
- **Isolation:** with every node on an internal Docker network with no route out, both chains ran normally for an epoch (tested).
- **Partition: fixed by turning off sync fork resistance.**
  - **What happened:** a validator cut off from the others keeps producing on its own fork (it still reaches the Clock). On reconnecting, it refused the majority's chain: `Failed to add synced block 935: {too_far_below_top,935,967}`.
  - **Cause:** æternity's fork resistance (`sync.sync_allowed_height_from_top`) rejects synced blocks more than N heights below the node's own top. The schema's default is **20**, not the 100 its documentation says. At 3 s a block, that's one minute: any partition longer than a minute left the cut-off validator on its own fork for good.
  - **Fix:** `sync_allowed_height_from_top: 0` on the validators (`make_configs.py`). Then a returning validator takes the heavier chain, the majority's, which has more real blocks; its own fork, mostly holes, is dropped. Fork resistance protects public proof-of-work chains from outside miners; Averato Chain has three known validators and no outsiders.
  - **Tested:** validator 3 apart for 2 minutes, then reconnected: on the majority chain within 10 s.
  - **The first failure** (all three apart, after moving every node between Docker networks) was the same cause: three forks, each refusing the others. Recovery then was clearing two validators' chain data.
  - **Tested again:** validator 3 apart for 5½ minutes, across an epoch boundary: rejoined within 10 s. Clock 3, 12 blocks off on its own fork, dropped it on restart.
- **Silent isolation: a node can be alone while reporting two peers.**
  - **What happens:** a trusted peer (one in `peers:`) that arrives from a different address is refused: "trusted peer address changed … rejecting connection". It happens after a network change, or with a container on two Docker networks.
  - **What it looks like:** `/v3/status` still says `peer_count: 2`, which counts known peers, while `peer_connections` is 0 in and 0 out. This is how the first partition happened without anyone seeing it.
  - **What to do:** give each node one fixed address (on the DGX machines, its private-network address), and restart a node after its address changes.
  - **Watching for it:** `chain/health.py` checks live connections and that every node is on the same top block.
- **One outbound connection per address group.**
  - **What happens:** by default a node dials only one peer per /16 address group (`sync.single_outbound_per_group: true`). All our nodes share one group: the Docker network today, and the private network between the machines later.
  - **What it caused:** after a cut, validators 2 and 3 had each dialled validator 1, and neither would dial the other. The link stayed missing for good, and validator 1 became a single point of failure.
  - **Fix:** `single_outbound_per_group: false` on every node (`make_configs.py`).
- **Dead connections stay "connected".** A validator cut off for 2 minutes still showed 2 live connections. Only a timed-out request closes one. So the production gate (below) pings rather than counting connections, and `health.py` also compares the nodes' top blocks.

## Energy-backed AVER (v0.6): status

- **Done:** `EnergyMint` and the energy-backed `AverToken`, with tests on the development node (spec §5.3, §15). After every step, the tests check that the supply equals delivered minus settled energy.
- **Live chain:** still runs the L1 token, with the demo's test AVER. The v0.6 contracts replace it at a redeploy once VClaw has answered §18, questions 9–13.
- **Next (L2):** the meter gateway, which checks signed readings against the grid operator's data, and producer onboarding.

## Our changes to æternity (fork github.com/averato/averato_chain, branch `averato`, image `v7.3.0-averato.1`)

1. **A validator cut off from the others stops producing** (`apps/aecore/src/aec_hc_quorum.erl`, called from `aec_conductor:hc_next_producer/1`).
   - **Setting:** `sync.hc_produce_min_live_peers` (0 = upstream behaviour; ours: 1).
   - **The rule:** the validator produces blocks and holes only while that many of its trusted peers answered a ping in the last 9 s. Pings go out at most every 2 s, with a 1.5 s deadline.
   - **Why a ping, not the connection count:** a connection whose network has gone stays "connected" for minutes (measured: 2 minutes cut off, still 2 live connections).
   - **The effect:** with three validators, any two keep the chain going. One alone builds no fork; it waits, and takes the chain again when it returns.
2. **Sync retries after a failed fork-point search** (`aec_sync`). If the peer's chain moved during the search (`header_not_found`), the peer is pinged again after 2 s. The answer carries the peer's current top, and sync starts afresh from there instead of waiting for the next regular ping.

## Open issues
1. **Decision D6:** the admin multisig's three keys are placeholders until their holders are named.
2. **Validator 2 and Clock 2 to DGX 2,** and the third DGX node when it is available.
