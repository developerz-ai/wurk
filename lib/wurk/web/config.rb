# frozen_string_literal: true

require 'forwardable'
require 'rack/builder'

module Wurk
  class Web
    # Web UI configuration. Holds the authorization callback documented in
    # docs/target/sidekiq-ent.md §9.2 — a Rack-level hook called with
    # `(env, method, path)` per request. Truthy return proceeds; falsey
    # short-circuits to 403.
    #
    # Wurk ships the Ent feature in the free gem. No license check; the
    # block runs unconditionally when present.
    #
    # Example:
    #
    #   Wurk::Web.configure do |c|
    #     c.authorization do |env, method, _path|
    #       user = env['warden']&.user
    #       method == 'GET' ? user&.support? || user&.admin? : user&.admin?
    #     end
    #   end
    #
    # When no block is registered, every request is authorized (matches
    # Sidekiq's default — no auth until the user opts in).
    class Config
      extend Forwardable

      # String forms that mean "off" — so `config.web.read_only = ENV[...]`
      # doesn't flip on when the env var is "0"/"false"/empty.
      FALSEY_STRINGS = ['', '0', 'false', 'no', 'off'].freeze

      # Firefox-profiler endpoints for the Profiles pane (spec §25.2). The
      # dashboard uploads a stored profile to `profile_store_url` and redirects
      # the operator to `profile_view_url % <returned-hash>`. Overridable for
      # self-hosted profiler instances.
      PROFILE_VIEW_URL  = 'https://profiler.firefox.com/public/%s'
      PROFILE_STORE_URL = 'https://api.profiler.firefox.com/compressed-store'

      # Hash-style settings, same surface as Sidekiq::Web::Config (#204):
      # gems and apps write `Sidekiq::Web.configure { |c| c[:csrf] = false }`.
      # Seeded like upstream's OPTIONS; unknown keys are stored verbatim so a
      # setting wurk doesn't consume still round-trips (e.g. :csrf — wurk's
      # extension POST guard is the Sec-Fetch-Site check in
      # ExtensionsController, spec §25.1, not a token).
      OPTIONS = {
        profile_view_url: PROFILE_VIEW_URL,
        profile_store_url: PROFILE_STORE_URL
      }.freeze

      # Sidekiq's built-in dashboard tabs (spec §25.3). The `tabs` hash starts
      # as a copy of this; extensions add to it via `register_extension` or by
      # mutating `tabs` directly — the same surface third-party gems use.
      DEFAULT_TABS = {
        'Dashboard' => '', 'Busy' => 'busy', 'Queues' => 'queues',
        'Retries' => 'retries', 'Scheduled' => 'scheduled', 'Dead' => 'morgue',
        'Metrics' => 'metrics', 'Profiles' => 'profiles'
      }.freeze

      # Tab paths the SPA already renders natively (Sidekiq DEFAULT_TABS plus
      # wurk's Pro/Ent extras). A gem re-registering one of these — e.g.
      # a bare `tabs['Cron'] = 'cron'` — must not produce a duplicate nav item, so
      # `custom_tabs` filters them out. One an extension answers stays: sidekiq-cron's
      # tab shows that gem's jobs, which the native page knows nothing about.
      NATIVE_TAB_PATHS = %w[
        busy queues retries scheduled dead morgue metrics profiles
        batches limiters cron search
      ].freeze

      # Locale tags the shipped SPA bundle carries copy for, in menu order.
      # Mirrors `availableLocales` in frontend/src/i18n/index.ts — the pair is
      # pinned by WebConfigTest, since a bundle added on one side only would
      # make the server negotiate a locale the SPA can't render (or refuse one
      # it can).
      BUNDLED_LOCALES = %w[en es fr de pt-BR ja zh-CN ar].freeze

      # Preferences the SPA's theme runtime understands (frontend/src/theme.ts).
      # 'system' follows the visitor's OS; the palettes themselves are the two
      # `data-theme` values.
      THEMES = %w[light dark system].freeze

      # Host-app Rack middleware stacked in front of the dashboard, newest
      # last. Each entry is `[middleware, args, block]`. The LIVE array, like
      # Sidekiq::Web::Config#middlewares — callers mutate it directly
      # (sidekiq-cron's tests do `c.middlewares.clear`), so `#rack_app`
      # detects drift instead of this returning a frozen copy.
      attr_reader :middlewares

      def initialize
        reset!
      end

      def_delegators :@options, :[], :[]=, :fetch, :key?, :has_key?, :merge!, :dig

      # Firefox-profiler URLs — named views over the same @options keys the
      # bracket surface exposes, so `c[:profile_view_url] = …` and
      # `c.profile_view_url = …` can't drift apart.
      def profile_view_url  = @options[:profile_view_url]
      def profile_store_url = @options[:profile_store_url]

      def profile_view_url=(value)
        @options[:profile_view_url] = value
      end

      def profile_store_url=(value)
        @options[:profile_store_url] = value
      end

      # Optional banner copy shown by the dashboard in read-only mode. Nil →
      # the SPA falls back to its localized default ("Read-only mode"). Lets a
      # host explain *why* it's read-only — e.g. the public demo sets
      # "This is a public demo — actions are disabled."
      attr_accessor :read_only_message

      # Dashboard language. `offered_locales` is the set the server negotiates
      # a request's `Accept-Language` against before emitting the SPA's
      # `data-locale` hint (see Wurk::Web::LocaleNegotiator): it starts as the
      # locales the bundle ships and may be narrowed, or widened with one the
      # host supplies copy for through `translations`. `default_locale` is the
      # hint used when the header asks for nothing offered — nil emits no hint
      # at all, leaving the browser's own preference list to decide.
      #
      # Not to be confused with `locales` above: that is the extension
      # renderer's locale-*directory* list, a separate i18n system for
      # server-rendered third-party tabs.
      attr_accessor :offered_locales, :default_locale

      # Dashboard theme hint. The SPA resolves 'light', 'dark' or 'system'
      # (the default) out of localStorage; this is what it falls back to for a
      # visitor who has never picked one. Injected ahead of the shell's
      # pre-paint script so a host default paints with everything else instead
      # of flashing the other palette. nil emits nothing. Initialization and
      # reset! sample WURK_WEB_DEFAULT_THEME through the validating writer;
      # later explicit assignments (including nil) override that seed.
      attr_reader :default_theme

      def default_theme=(value)
        theme = value&.to_s
        unless theme.nil? || THEMES.include?(theme)
          raise ArgumentError, "default_theme must be one of #{THEMES.inspect} (got #{value.inspect})"
        end

        @default_theme = theme
      end

      # Cap on concurrent live-update (SSE) streams per web process. Each open
      # stream pins a server thread, so nil (the default) derives the cap from
      # the server's thread count, leaving the rest for ordinary requests;
      # 0 turns streaming off, and the SPA falls back to polling.
      attr_reader :max_streams

      def max_streams=(value)
        unless value.nil? || (value.is_a?(::Integer) && value >= 0)
          raise ArgumentError, "max_streams must be nil or an Integer >= 0 (got #{value.inspect})"
        end

        @max_streams = value
      end

      # Host copy overrides for the dashboard, keyed by locale tag and
      # deep-merged over the shipped bundle by the SPA:
      #
      #   c.translations = { 'en' => { 'nav' => { 'queues' => 'Pipelines' } } }
      #
      # Keyed rather than flat because the negotiated hint is not the last
      # word — a `?locale=` link or a stored pick outranks it — so the entry
      # has to be chosen in the browser, against the locale actually rendered.
      attr_reader :translations

      def translations=(value)
        raise ArgumentError, "translations must be a Hash (got #{value.class})" unless value.is_a?(::Hash)

        value.each do |locale, copy|
          validate_translation_hash!(copy, "translations[#{locale.inspect}]")
        end
        @translations = value
      end

      # Registers a `(env, method, path) -> truthy/falsey` block. Re-calling
      # overwrites; the spec exposes a single hook, not a chain.
      def authorization(&block)
        @authorization = block if block
        @authorization
      end

      # Web-extension surface (spec §25.2). Third-party gems (sidekiq-cron,
      # sidekiq-unique-jobs, sidekiq-status, …) register dashboard tabs at load
      # time. `tabs` is a mutable name→path hash seeded from DEFAULT_TABS;
      # `custom_job_info_rows` collects callables that add rows to the job
      # detail view; `app_url` / `assets_path` mirror Sidekiq's accessors.
      # `locales` is the mutable locale-directory list extensions append to
      # (`Sidekiq::Web.configure.locales << dir`) — the Extension renderer's
      # `t()` reads en.yml from every listed dir. Wurk's own SPA i18n is
      # separate, so it starts empty.
      attr_reader :tabs, :extensions, :locales
      # Upstream's ERB view-directory list. Wurk's dashboard is the SPA, and
      # extension views resolve from their own root_dir, so appending here is
      # accepted and ignored — it exists so gems doing `views << dir` boot.
      attr_reader :views
      attr_accessor :custom_job_info_rows, :app_url, :assets_path

      # Matches Sidekiq::Web::Config#register_extension (aliased `register`,
      # spec §25.2): `tab` is the label(s), `index` the path(s), `name` the
      # asset namespace. `tab`/`index` are zipped into the `tabs` hash
      # (label => path) so the tab surfaces in the SPA nav via /api/meta, and
      # the extension's `registered(app)` routes/ERB views are served by
      # Wurk::Web::Extension::Renderer under `ext/:name/*` (#187) — the SPA's
      # Extension page embeds the rendered HTML. Yields self to an optional
      # block for further config, and returns self. The wide keyword signature
      # matches Sidekiq::Web::Config#register_extension (spec §25.2).
      def register_extension(extension, name:, tab:, index:, root_dir: nil,
                             cache_for: 86_400, asset_paths: nil)
        Array(tab).zip(Array(index)).each { |label, path| @tabs[label] = path if label }
        # Upstream registers root_dir/locales automatically; extensions
        # without a root_dir append their dir to `locales` themselves.
        @locales << ::File.join(root_dir, 'locales') if root_dir
        @extensions << {
          extension: extension, name: name, tab: tab, index: index,
          root_dir: root_dir, cache_for: cache_for, asset_paths: asset_paths
        }
        yield self if block_given?
        self
      end
      alias register register_extension

      # Tabs the SPA should render in the nav: everything registered beyond the
      # Sidekiq defaults and wurk's own native pages, as `{ name:, path:,
      # ext_name: }`. `ext_name` ties the tab back to a registered extension so
      # the Extension page can fetch its server-rendered view from
      # `ext/:ext_name/*`; nil for tabs added by bare `tabs[]=` mutation (the
      # SPA falls back to the iframe embed for those).
      def custom_tabs
        @tabs.filter_map do |name, path|
          # Same trailing-slash normalization as extension_for_index, so a
          # native path registered as "cron/" doesn't duplicate the native tab.
          next if DEFAULT_TABS.key?(name)

          owner = extension_for_index(path)
          next if owner.nil? && NATIVE_TAB_PATHS.include?(path.to_s.delete_suffix('/'))

          { name: name, path: path.to_s, ext_name: owner&.dig(:name)&.to_s }
        end
      end

      # The registered extension whose `index` covers `path` ("locks/" and
      # "locks" are the same index).
      def extension_for_index(path)
        norm = path.to_s.delete_suffix('/')
        @extensions.find { |e| Array(e[:index]).any? { |i| i.to_s.delete_suffix('/') == norm } }
      end

      # Evaluate the registered `custom_job_info_rows` against a job (spec
      # §25.2), returning `[[label, value], …]` for the SPA's job-detail modal.
      # Each row is a callable (`call(job)`) or a Sidekiq-style `add_pair(job)`
      # object; a row that raises or returns a non-pair is skipped so one bad
      # extension can't break the job views.
      def job_info_pairs(job)
        return [] if @custom_job_info_rows.empty?

        @custom_job_info_rows.filter_map { |row| job_info_pair(row, job) }
      end

      # Sidekiq-compatible (`Sidekiq::Web.use`). Registers a Rack middleware
      # that wraps the dashboard, in front of the authorization hook, so a
      # host app can gate the UI with Devise/Warden/Sorcery/Rack::Auth::Basic
      # without writing its own middleware. `args` and an optional block pass
      # straight through to the middleware's `new`. Each inner app's chain is
      # cached until the middleware configuration changes.
      def use(middleware, *args, &block)
        @middlewares << [middleware, args, block]
      end

      # Builds the host-middleware chain wrapping `inner`, cached per `inner`
      # (by identity) against a snapshot of `middlewares`. Per inner because
      # two callers live side by side — the engine's MiddlewareStack and the
      # standalone `Sidekiq::Web.call` — and a single slot made each request
      # on one evict the other's chain. The snapshot matters because
      # `middlewares` is the live array (upstream surface): direct mutation
      # after the first request triggers a rebuild instead of silently serving
      # the stale chain. Copy triples and positional-argument lists so edits
      # cannot mutate the snapshot too; argument objects and blocks retain
      # their identities (their internal mutations are not tracked). Steady
      # state is one Hash lookup plus an == over a handful of entries.
      def rack_app(inner)
        snapshot, app = @rack_apps[inner]
        return app if app && snapshot == @middlewares

        stack = middleware_snapshot
        app = ::Rack::Builder.new do
          stack.each { |middleware, args, block| use(middleware, *args, &block) }
          run inner
        end.to_app
        @rack_apps[inner] = [stack, app]
        app
      end

      # Read-only mode. When on, the Authorization middleware blocks every
      # non-GET request (retry/kill/add_to_queue/delete/pause/unpause/clear) with
      # 403, and the SPA hides destructive actions via the /api/meta flag.
      # Defaults from WURK_WEB_READ_ONLY=1 so a viewer-only deploy (e.g. the
      # public demo) needs no Ruby config.
      def read_only=(value)
        @read_only = value.is_a?(String) ? !FALSEY_STRINGS.include?(value.strip.downcase) : !!value
      end

      def read_only?
        @read_only
      end

      def reset!
        @options = OPTIONS.dup
        @authorization = nil
        @read_only = env_read_only?
        @read_only_message = nil
        self.default_theme = ENV.fetch('WURK_WEB_DEFAULT_THEME', nil)
        @max_streams = nil
        @middlewares = []
        @rack_apps = {}.compare_by_identity
        init_extensions!
        init_locales!
      end

      # Returns true when no block is registered, otherwise the block's
      # truthiness. The `path` argument is the engine-relative path so a
      # consumer mounting under `/wurk` sees `/api/stats`, not the host's
      # absolute path — that matches Sidekiq's contract.
      def authorized?(env, method, path)
        return true if @authorization.nil?

        !!@authorization.call(env, method, path)
      end

      private

      def middleware_snapshot
        @middlewares.map { |middleware, args, block| [middleware, args.dup, block] }
      end

      def validate_translation_hash!(copy, path)
        raise ArgumentError, "#{path} must be a Hash (got #{copy.class})" unless copy.is_a?(::Hash)

        copy.each do |key, value|
          child_path = "#{path}[#{key.inspect}]"
          case value
          when ::Hash
            validate_translation_hash!(value, child_path)
          when ::String
            next
          else
            raise ArgumentError, "#{child_path} must be a String or Hash (got #{value.class})"
          end
        end
      end

      # Read like {#read_only=}: a `true` taken for "off" would leave the dashboard
      # writable for someone who asked for the opposite.
      def env_read_only?
        !FALSEY_STRINGS.include?(ENV['WURK_WEB_READ_ONLY'].to_s.strip.downcase)
      end

      def init_extensions!
        @tabs = DEFAULT_TABS.dup
        @extensions = []
        @locales = []
        @views = []
        @custom_job_info_rows = []
        @app_url = nil
        @assets_path = nil
      end

      def init_locales!
        # Dup'd like `tabs`: hosts narrow the list in place (`delete`) as often
        # as they replace it, and a frozen default would raise on the first.
        @offered_locales = BUNDLED_LOCALES.dup
        @default_locale = nil
        @translations = {}
      end

      def job_info_pair(row, job)
        pair = job_info_row_value(row, job)
        return unless pair.is_a?(::Array) && pair.size == 2

        [pair[0].to_s, pair[1].to_s]
      rescue ::StandardError
        nil
      end

      def job_info_row_value(row, job)
        return row.call(job) if row.respond_to?(:call)

        row.add_pair(job) if row.respond_to?(:add_pair)
      end
    end

    class << self
      def config
        @config ||= Config.new
      end

      # With a block: yields the config (the documented configure form).
      # Without: returns it — upstream's blockless-getter form, which gems
      # use as `Sidekiq::Web.configure.tabs` (#204).
      def configure
        block_given? ? yield(config) : config
      end

      # Class-level shorthand for `config.use` — mirrors `Sidekiq::Web.use`.
      def use(...)
        config.use(...)
      end

      # Class-level extension surface — gems call these straight off
      # `Sidekiq::Web` (e.g. `Sidekiq::Web.register(Ext, name:, tab:)` or
      # `Sidekiq::Web.tabs["Locks"] = "locks"`), not only inside `configure`.
      def register(extension, **, &)
        config.register_extension(extension, **, &)
      end
      alias register_extension register

      def tabs
        config.tabs
      end

      def locales
        config.locales
      end

      def views
        config.views
      end

      def middlewares
        config.middlewares
      end

      def custom_job_info_rows
        config.custom_job_info_rows
      end

      def app_url
        config.app_url
      end

      def app_url=(value)
        config.app_url = value
      end

      def assets_path
        config.assets_path
      end

      def assets_path=(value)
        config.assets_path = value
      end

      # Test helper — exposed for parity with `Wurk::Limiter.reset_config!`.
      # Production callers should not need to drop the auth block at runtime.
      def reset_config!
        @config = nil
      end
    end

    # Rack middleware inserted into the engine. Resolves PATH_INFO + REQUEST_METHOD
    # from `env` and delegates to `Wurk::Web.config`. The engine's mount path
    # is stripped via `SCRIPT_NAME` so the callback sees engine-relative paths.
    class Authorization
      FORBIDDEN_BODY = 'Forbidden'
      READ_ONLY_BODY = 'Read-only mode'
      FORBIDDEN_HEADERS = { 'Content-Type' => 'text/plain' }.freeze
      # Methods allowed while read-only. Anything else is a mutation and 403s.
      SAFE_METHODS = %w[GET HEAD OPTIONS].freeze

      # `api_handoff: false` for a mount that never routes to Wurk::API (the
      # standalone `Sidekiq::Web.call`), where a `/api/v1` path is just an
      # extension path and read-only must refuse it here like any other.
      def initialize(app, api_handoff: true)
        @app = app
        @api_handoff = api_handoff
      end

      def call(env)
        method = env['REQUEST_METHOD']
        path = routed_path(env)
        config = Wurk::Web.config
        return forbidden(FORBIDDEN_BODY) unless config.authorized?(env, method, path)

        # The machine API's own read-only refusal is an RFC-9457 problem
        # document with a slug a client can branch on; this one is the string
        # "Read-only mode" in text/plain. Same verdict either way, so hand the
        # decision down rather than answering here — stamping the env is what
        # makes mount mode 1 (and nothing else) inherit `WURK_WEB_READ_ONLY`.
        # The host's `authorized?` block above still applies: it gates the
        # mount, and a machine client reaching this path chose that mount.
        if @api_handoff && ::Wurk::API.engine_serves?(path)
          env[::Wurk::API::READ_ONLY_ENV] = true if config.read_only?
          return @app.call(env)
        end

        return forbidden(READ_ONLY_BODY) if config.read_only? && !SAFE_METHODS.include?(method)

        @app.call(env)
      end

      private

      # The path as both routers behind this gate read it, and as a Rails `mount`
      # hands it over. `map` in a config.ru does not squeeze it, and a hook that
      # asks for a role on `/api/retries` must not miss `//api/retries`.
      def routed_path(env)
        path = "/#{env['PATH_INFO']}".squeeze('/')
        path == '/' ? path : path.delete_suffix('/')
      end

      def forbidden(body)
        [403, FORBIDDEN_HEADERS.dup, [body]]
      end
    end

    # Engine Rack middleware that applies the host-registered `Wurk::Web.use`
    # chain (Devise/Warden/Sorcery/Rack::Auth::Basic) in front of the
    # dashboard. Inserted ahead of `Authorization` so host auth runs first and
    # its `env` (e.g. `env['warden']`) is visible to the authorization hook.
    # The chain is built lazily on first request — after host initializers
    # have run — then memoized on the Config.
    class MiddlewareStack
      def initialize(app)
        @app = app
      end

      def call(env)
        Wurk::Web.config.rack_app(@app).call(env)
      end
    end
  end
end
