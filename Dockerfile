# The Averato Ledger, on its own (github.com/averato/averato_ledger). Build context: this repository.
#   docker build -t averato-ledger .
# averato_pq (github.com/averato/averato_pq) provides the hybrid-signature NIF, verifying only; PQ_REF pins its commit.

# ---- averato_pq: the NIF ---------------------------------------------------
FROM rust:1.90.0-slim-bookworm AS pq
ARG PQ_REF=6ec6f007d8b188c3f45995cd30511492ba893c19
RUN apt-get update && apt-get install -y --no-install-recommends git ca-certificates && rm -rf /var/lib/apt/lists/*
RUN git clone https://github.com/averato/averato_pq.git /pq && cd /pq && git checkout "$PQ_REF" \
    && cargo build --release --locked -p averato_pq_nif \
    && mkdir -p erlang/priv && cp target/release/libaverato_pq_nif.so erlang/priv/

# ---- build -----------------------------------------------------------------
FROM erlang:27 AS build
RUN curl -fsSL -o /usr/local/bin/rebar3 https://s3.amazonaws.com/rebar3/rebar3 && chmod +x /usr/local/bin/rebar3
WORKDIR /src
COPY . ./
COPY --from=pq /pq/erlang ./_checkouts/averato_pq
RUN rm -rf _build && rebar3 as docker release

# ---- runtime ---------------------------------------------------------------
FROM erlang:27
RUN apt-get update && apt-get install -y --no-install-recommends postgresql-client && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=build /src/_build/docker/rel/averato_ledger ./rel
COPY db/migrations ./db/migrations
COPY deploy/entrypoint.sh ./entrypoint.sh
RUN chmod +x ./entrypoint.sh
ENV RELEASE=averato_ledger
ENTRYPOINT ["/app/entrypoint.sh"]
