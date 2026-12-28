# frozen_string_literal: true

Wurk::Engine.routes.draw do
  # Sidekiq Web's machine-readable routes (free §25.4), upstream's shapes, for
  # uptime checks and scripts. `HEAD /` is declared before `root`, which would
  # otherwise answer it with the SPA shell and never touch Redis.
  match '/', to: Wurk::Web::StatsRoutes, via: :head
  get 'stats', to: Wurk::Web::StatsRoutes, format: false
  get 'stats/queues', to: Wurk::Web::StatsRoutes, format: false
  get 'dashboard/stats', to: Wurk::Web::StatsRoutes, format: false

  root to: 'dashboard#index'

  # JSON APIs consumed by the SPA. Nested under whatever mount the host chose.
  # `format: false`: `/api/busy/stop.json` would be a second path to the same
  # action, one the host's authorization hook has no reason to know.
  scope :api, format: false, defaults: { format: :json } do
    get  'meta',             to: 'api#meta'
    get  'stats',            to: 'api#stats'
    get  'queues',           to: 'api#queues'
    get  'queues/:name',     to: 'api#queue', as: :api_queue, constraints: { name: %r{[^/]+} }
    post 'queues/:name/clear',  to: 'api#clear_queue', as: :api_clear_queue, constraints: { name: %r{[^/]+} }
    post 'queues/:name/delete', to: 'api#delete_queue_job', as: :api_delete_queue_job, constraints: { name: %r{[^/]+} }
    # Per-queue Pause/Unpause (Pro §6, §10.1): toggles membership of the `paused`
    # SET that fetchers consult. Read-only mode 403s these via Authorization.
    post 'queues/:name/pause',   to: 'api#pause_queue',   as: :api_pause_queue,   constraints: { name: %r{[^/]+} }
    post 'queues/:name/unpause', to: 'api#unpause_queue', as: :api_unpause_queue, constraints: { name: %r{[^/]+} }

    # Job-set mutations (retry/delete/kill/add_to_queue/clear). The SPA posts to
    # these; the Authorization middleware 403s every non-GET in read-only mode,
    # so they need no extra guard. `:key` is "<score>|<jid>" (Wurk::SortedEntry#id);
    # `all/:cmd` operates over the whole set; the bare collection POST is a bulk
    # action over `keys[]`. Spec: docs/target/sidekiq-free.md §25.4.
    # `all/:cmd` is intentionally unconstrained: the controller validates `:cmd`
    # against the per-set whitelist and returns a JSON 400 for an unknown action,
    # matching the single/bulk contract. A route-level constraint would turn that
    # into a 404 route miss instead.
    #
    # Responses: 200 `{ ok: true, count }`; 400 `{ error }` for an unknown cmd
    # or too many keys; 404 `{ error: 'unknown job' }` when a single key is
    # gone. The single (`<set>/:key`), bulk (`<set>`) and
    # `scheduled/all/add_to_queue` paths apply entry by entry and answer 422
    # `{ ok: false, count, failed: [{ key, error }] }` when any entry raised —
    # `count` is what WAS applied, so the client must refetch the list.
    # Listings answer `{ total, page, count, max_page, entries }`; `page` is
    # the page actually served (clamped to `max_page`), and a `?substr=`
    # listing adds `filtered_total` + `filtered_total_exact` (false: lower
    # bound) and the stretch of the set it read: `cursor`, `scanned` and
    # `next_cursor`, the `?cursor=` that reads on. `<set>/groups` answers a
    # stretch by error, `<set>/groups/:group` lists one error's jobs and
    # `<set>/groups/:group/:cmd` applies a cmd to them. They are paths of their
    # own because a server that predates them would ignore a parameter, list or
    # change the whole set, and say it was the group; during a rolling deploy it
    # answers 404 instead. Listing rows leave out `error_backtrace`;
    # `GET <set>/:key` answers one entry with it, or 404 `{ error: 'unknown job' }`.
    get  'retries',          to: 'api#retries'
    post 'retries',          to: 'api#retries_bulk',   as: :api_retries_bulk
    post 'retries/all/:cmd', to: 'api#retries_all',    as: :api_retries_all
    get  'retries/groups',   to: 'api#retry_groups',   as: :api_retry_groups
    get  'retries/groups/:group', to: 'api#retries', as: :api_retry_group_jobs
    post 'retries/groups/:group/:cmd', to: 'api#retries_group', as: :api_retries_group
    post 'retries/:key',     to: 'api#retry_job', as: :api_retry_job, constraints: { key: %r{[^/]+} }
    get  'retries/:key',     to: 'api#retry_entry', as: :api_retry_entry, constraints: { key: %r{[^/]+} }
    get  'scheduled',        to: 'api#scheduled'
    post 'scheduled',          to: 'api#scheduled_bulk', as: :api_scheduled_bulk
    post 'scheduled/all/:cmd', to: 'api#scheduled_all',  as: :api_scheduled_all
    post 'scheduled/:key',     to: 'api#scheduled_job',  as: :api_scheduled_job, constraints: { key: %r{[^/]+} }
    get  'scheduled/:key',   to: 'api#scheduled_entry', as: :api_scheduled_entry, constraints: { key: %r{[^/]+} }
    get  'dead',             to: 'api#dead'
    post 'dead',             to: 'api#dead_bulk',      as: :api_dead_bulk
    post 'dead/all/:cmd',    to: 'api#dead_all',       as: :api_dead_all
    get  'dead/groups',      to: 'api#dead_groups',    as: :api_dead_groups
    get  'dead/groups/:group', to: 'api#dead', as: :api_dead_group_jobs
    post 'dead/groups/:group/:cmd', to: 'api#dead_group', as: :api_dead_group
    post 'dead/:key',        to: 'api#dead_job',       as: :api_dead_job, constraints: { key: %r{[^/]+} }
    get  'dead/:key',        to: 'api#dead_entry', as: :api_dead_entry, constraints: { key: %r{[^/]+} }
    get  'processes',        to: 'api#processes'
    get  'workers',          to: 'api#workers'
    # Wurk uses split POST /api/busy/quiet and /api/busy/stop requests, not free
    # spec §25.4 POST /busy with identity/quiet/stop params. Request-shape parity
    # is unsupported; see docs/idea/parity-divergences.md#busy-control-http-request-shape-parity-is-unsupported.
    # Read-only mode 403s these via the Authorization middleware.
    post 'busy/quiet', to: 'api#quiet_process', as: :api_quiet_process
    post 'busy/stop',  to: 'api#stop_process',  as: :api_stop_process
    # Flows (Wurk::Flow) read the way the batches below them do — a paged index
    # plus one document per id — because a flow *is* the parent relation between
    # batches. `abandon` is the kill switch (slice 11 decision 4): a non-GET, so
    # read-only mode 403s it via the Authorization middleware, no guard needed
    # here.
    get  'flows',            to: 'api#flows'
    get  'flows/:fid',       to: 'api#flow', as: :api_flow, constraints: { fid: %r{[^/]+} }
    post 'flows/:fid/abandon', to: 'api#abandon_flow', as: :api_abandon_flow, constraints: { fid: %r{[^/]+} }
    get  'batches',          to: 'api#batches'
    get  'batches/:bid',     to: 'api#batch', as: :api_batch, constraints: { bid: %r{[^/]+} }
    get  'limiters',         to: 'api#limiters'
    # Limiter names, loop ids, flow and batch ids are user-chosen and may carry
    # dots; without the segment constraint Rails reads `.b` as a format and the
    # route 404s.
    post 'limiters/:name/reset', to: 'api#reset_limiter', as: :api_reset_limiter, constraints: { name: %r{[^/]+} }
    get  'cron',             to: 'api#cron'
    post 'cron/:lid/pause',  to: 'api#pause_cron', as: :api_pause_cron, constraints: { lid: %r{[^/]+} }
    post 'cron/:lid/unpause', to: 'api#unpause_cron', as: :api_unpause_cron, constraints: { lid: %r{[^/]+} }
    post 'cron/:lid/enqueue', to: 'api#enqueue_cron', as: :api_enqueue_cron, constraints: { lid: %r{[^/]+} }
    get  'cron/:lid/history', to: 'api#cron_history', as: :api_cron_history, constraints: { lid: %r{[^/]+} }
    get  'metrics',          to: 'api#metrics'
    get  'metrics/:klass',   to: 'api#metrics_for_job', as: :api_metrics_for_job, constraints: { klass: %r{[^/]+} }
    get  'history/snapshots', to: 'api#history_snapshots', as: :api_history_snapshots
    get  'history/:bucket', to: 'api#history', as: :api_history
    get  'queue-history/:bucket', to: 'api#queue_history', as: :api_queue_history
    get  'search',           to: 'api#search'
    get  'profiles',         to: 'api#profiles'
    get  'stream',           to: 'api#stream' # SSE
  end

  # The machine-facing HTTP API (lib/wurk/api/) — mount mode 1 of three. An app
  # that already mounts the engine gets it at `<mount>/api/v1` for free once a
  # token exists; `Wurk::API.serves?` decides per request, so with none the
  # constraint fails, Rails falls through, and there is no surface to find. It
  # shares the /api prefix with the dashboard's own JSON API above; the
  # constraint — not the declaration order — is what keeps those matching. It
  # claims every version-shaped path rather than `/v1` alone, so an unknown
  # version reaches the app and comes back as the same `unsupported_api_version`
  # problem document the other two mounts answer with.
  #
  # Nested here it also inherits both engine middlewares — the host's
  # `Wurk::Web.use` chain, then `Wurk::Web::Authorization`
  # (lib/wurk/engine.rb) — so a dashboard behind Devise keeps gating this path
  # too. The `Wurk::Web.configure` authorization hook (403 on falsey,
  # sidekiq-ent §9.2) and the read-only gate both live in Authorization, and
  # the hook runs before the machine-API handoff (lib/wurk/web/config.rb):
  # the host hook gates `/v1` paths too, and a valid machine bearer token does
  # NOT bypass it — bearer auth lives only inside `Wurk::API::App#handle`
  # (lib/wurk/api/app.rb), downstream of both middlewares, so a session-bound
  # hook (`env['warden']&.user`) 403s before the token is ever consulted. A
  # machine client that cannot pass a browser login wants mode 2 instead:
  # `mount Wurk::API => '/wurk-api'` in the host's own routes, declared BEFORE
  # the engine when its path extends the engine's — Rails matches a mounted app
  # by bare string prefix, so `mount Wurk::Engine => '/wurk'` declared first
  # swallows every `/wurk-api/...` request.
  mount Wurk::API => Wurk::API::ENGINE_MOUNT, constraints: ->(request) { Wurk::API.serves?(request.path_info) }

  # Profiles (v8.0+) — not under /api: `:key/data` streams the gzipped gecko
  # blob with a gzip Content-Encoding; `POST :key` uploads the profile to the
  # Firefox profiler then 302s to its public view, and `GET :key` only follows
  # an upload already made (Sidekiq uploads on the GET; #101 W5). `:key` is
  # "<token>-<jid>". The `/data` route is declared first so it wins over the
  # bare `:key` match. Spec: docs/target/sidekiq-free.md §25.4.
  get  'profiles/:key/data', to: 'profiles#data', as: :profile_data, format: false, constraints: { key: %r{[^/]+} }
  get  'profiles/:key', to: 'profiles#show', as: :profile, constraints: { key: %r{[^/]+} }
  post 'profiles/:key', to: 'profiles#upload', as: :profile_upload, constraints: { key: %r{[^/]+} }

  # Third-party Web extensions (#187): server-rendered route + assets. The SPA's
  # Extension page fetches `ext/:name/<subpath>` and embeds the returned HTML;
  # `format: false` keeps dots in subpaths/filenames out of Rails' format logic.
  # An /ext URL with no matching registered extension falls through to the SPA
  # shell inside the controller (it's the SPA's own /ext/:tab client route).
  match 'ext/:name(/*subpath)', to: 'extensions#show', via: %i[get post put patch delete], as: :extension,
                                format: false, constraints: { name: %r{[^/]+} }
  get 'ext-assets/:name/*file', to: 'extensions#asset', as: :extension_asset,
                                format: false, constraints: { name: %r{[^/]+} }

  # SPA catch-all — let the SolidJS router handle the rest. `format: false`
  # because client routes carry user-chosen dots (`/queues/emails.critical`,
  # `/retries/1700000000.5-jid`) that Rails would otherwise read as a format
  # and 404 before the SPA loads; the HTML check then runs on Accept alone. A
  # path ending in a static-file extension still 404s, so a stale asset or
  # source-map URL doesn't come back as a 200 HTML page.
  static_file = /\.(?:js|mjs|css|map|json|png|jpe?g|gif|svg|ico|webp|woff2?|ttf|txt)\z/i
  get '*path', to: 'dashboard#index', format: false,
               constraints: ->(req) { req.format == :html && !req.path.match?(static_file) }

  # Sidekiq §25.4: store the SPA's language pick in the session, then reload
  # the shell so the first paint uses it. Declared after the GET catch-all so
  # its GET-only constraint keeps this POST out of the shell's path.
  post 'change_locale', to: 'dashboard#change_locale'
end
