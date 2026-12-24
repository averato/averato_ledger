-module(al_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10},
          [al_db:child_spec(),
           #{id => al_outbox, start => {al_outbox, start_link, []}},
           #{id => al_follower, start => {al_follower, start_link, []}},
           #{id => al_payments_follower, start => {al_payments_follower, start_link, []}},
           #{id => al_recon_scheduler, start => {al_recon_scheduler, start_link, []}},
           #{id => al_autosettle, start => {al_autosettle, start_link, []}},
           #{id => al_status, start => {al_status, start_link, []}},
           #{id => al_attest, start => {al_attest, start_link, []}}]}}.
