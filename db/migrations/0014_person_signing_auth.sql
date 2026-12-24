-- What a person's wallet signature covers, so the phone can read the transaction itself instead of taking a hash on
-- the Ledger's word (messenger lib/txcheck.js). CompanyAuth's text names Auth.tx_hash =
-- blake2b(rlp[810, 1, fee, gas_price, blake2b(network_id || tx)]); the gateway now gives the transaction (`tx`, as
-- for own-key agents) and the meta transaction's fee, gas price and the chain's network id (`auth`, a JSON object;
-- the text's "Network: aver" is a constant of the contract).
ALTER TABLE operations ADD COLUMN auth TEXT;
