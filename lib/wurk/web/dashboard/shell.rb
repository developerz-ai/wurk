# frozen_string_literal: true

require 'erb'
require 'json'
require 'net/http'
require 'uri'
require_relative '../asset_mount'
require_relative '../locale_negotiator'

module Wurk
  class Web
    module Dashboard
      # The SPA shell: the precompiled index.html with this request's mount
      # base, host copy, locale and theme hints and CSP nonce injected. Built
      # for the engine's DashboardController and the standalone Rack mount.
      #
      # `request` answers `script_name`, `get_header` and
      # `content_security_policy_nonce` (an ActionDispatch request or a
      # Dashboard::Controller::Request). `asset_base` is the URL prefix the
      # bundle is served under: the host's own prefix plus AssetMount::PREFIX
      # in the engine, the mount's in the standalone app.
      #
      # Development: when WURK_VITE_DEV=1 is set, fetches the shell from the
      # Vite dev server (default :5173) so contributors get HMR without
      # rebuilding the bundle on every change.
      class Shell
        # bin/dev exports VITE_PORT and vite.config.ts binds it, with strictPort, so this
        # has to read the same variable or an overridden port answers every page with a 500.
        def self.vite_dev_url
          "http://localhost:#{ENV.fetch('VITE_PORT', '5173')}#{vite_asset_base}"
        end

        # Vite serves the dev shell under its `base` (vite.config.ts), which is
        # the same path the bundle is mounted at — so derive it from
        # AssetMount::PREFIX to keep the Ruby side in lockstep. Fetching the
        # server root instead returns Vite's "did you mean /wurk-assets/" hint
        # page, not the shell (issue #181). A method, not a constant: loading
        # Wurk::Web can start from asset_mount.rb, before AssetMount exists.
        def self.vite_asset_base = "#{AssetMount::PREFIX}/"

        INDEX_FILE = 'index.html'
        # The SPA mount point, matched without its closing `>` so the locale hint
        # appends to whatever attributes the shell already carries.
        ROOT_DIV = '<div id="wurk-root"'
        # The theme hint's anchor. It is the one payload that has to land at the
        # *top* of <head> rather than before </head> with the others: the shell's
        # pre-paint script reads it, and that script runs before the stylesheet so
        # a host default never flashes the other palette.
        HEAD_OPEN = '<head>'
        # The built shell's asset URLs: Vite builds with a relative `base`
        # (frontend/vite.config.ts) so the bundle's own chunk and font URLs resolve
        # against wherever it is served from; only the shell needs an absolute
        # prefix, because it is served from the page URL, not the asset mount.
        RELATIVE_ASSET_URL = %r{(["'])\./}
        SCRIPT_OPEN = '<script'
        def initialize(request, asset_base:)
          @request = request
          @asset_base = asset_base
        end

        def html
          decorate_shell(spa_html)
        end

        private

        def decorate_shell(html)
          stamp_csp_nonce(inject_theme_default(inject_locale_hint(inject_head(html))))
        end

        # A host policy with a nonce generator (`script-src 'self' 'nonce-…'`)
        # refuses every inline script without the request's nonce, and the shell
        # cannot run without its injected mount base. Every <script> gets it, the
        # external module included, so a `'strict-dynamic'` policy loads it too.
        def stamp_csp_nonce(html)
          nonce = @request.content_security_policy_nonce
          return html unless nonce

          html.gsub(SCRIPT_OPEN) { %(#{SCRIPT_OPEN} nonce="#{::ERB::Util.html_escape(nonce)}") }
        end

        def spa_html
          ENV['WURK_VITE_DEV'] == '1' ? fetch_vite_dev_shell : read_built_index
        end

        # Block form deliberately: a string replacement would interpret `\0`/`\&`
        # backreferences inside the host-configured JSON these scripts carry.
        def inject_head(html)
          html.sub('</head>') do
            "#{mount_base_script}#{session_locale_script}#{host_translations_script}</head>"
          end
        end

        # A locale stored by change_locale is an explicit, current pick: the SPA
        # gives it priority over localStorage. Only a configured offered tag is
        # emitted, so a tampered session value cannot inject a script or select a
        # bundle the host does not advertise. Absent it, the Accept-Language hint
        # below stays the first-paint source exactly as before.
        def session_locale
          raw = @request.get_header('rack.session')&.[](:locale)
          config = ::Wurk::Web.config
          tag = raw.is_a?(String) ? raw : nil
          config.offered_locales.find { |offered| offered == tag } if tag
        end

        def session_locale_script
          locale = session_locale
          return '' unless locale

          %(<script>window.__WURK_SESSION_LOCALE__ = #{json_literal(locale)};</script>\n  )
        end

        # The SPA is mount-agnostic: it reads window.__WURK_BASE__ to build every API
        # URL and its client-router base, so the same precompiled bundle works whether
        # the host mounts the engine at /wurk, /sidekiq, or /admin/jobs. script_name
        # is the mount prefix ("/sidekiq"), or "" at the app root. Injected into every
        # served shell (built and Vite-dev) so a non-/wurk mount needs no rebuild.
        def mount_base_script
          base = @request.script_name.to_s.chomp('/')
          %(<script>window.__WURK_BASE__ = #{json_literal(base)};</script>\n  )
        end

        # Host copy overrides (Wurk::Web.config.translations), read once at SPA boot
        # by loadHostOverrides() in frontend/src/i18n/index.ts and deep-merged over
        # the shipped bundle for the locale in use.
        def host_translations_script
          overrides = ::Wurk::Web.config.translations
          return '' unless overrides.is_a?(::Hash) && !overrides.empty?

          %(<script type="application/json" id="wurk-i18n">#{json_literal(overrides)}</script>\n  )
        end

        # First-paint language hint, third in the SPA's precedence chain (`?locale=`
        # and a stored pick both outrank it), so it only decides the render for a
        # visitor who has never chosen. The negotiator returns a tag from the host's
        # offered list or nothing — request text never reaches the attribute — and
        # no hint at all is the right answer for an unrecognized language: the SPA
        # then falls through to navigator.languages.
        def inject_locale_hint(html)
          locale = session_locale || negotiated_locale
          return html unless locale

          html.sub(ROOT_DIV) { %(#{ROOT_DIV} data-locale="#{::ERB::Util.html_escape(locale)}") }
        end

        # First-paint theme default (Wurk::Web.config.default_theme), last in the
        # SPA's precedence chain behind a stored pick — so it only decides the
        # palette for a visitor who has never chosen one. No config emits nothing
        # and leaves the SPA on 'system', which follows the visitor's OS.
        def inject_theme_default(html)
          theme = ::Wurk::Web.config.default_theme
          return html unless theme

          script = %(<script>window.__WURK_THEME__ = #{json_literal(theme)};</script>)
          html.sub(HEAD_OPEN) { "#{HEAD_OPEN}\n    #{script}" }
        end

        def negotiated_locale
          config = ::Wurk::Web.config
          header = @request.get_header('HTTP_ACCEPT_LANGUAGE')
          ::Wurk::Web::LocaleNegotiator.call(header, offered: config.offered_locales) || config.default_locale
        end

        # JSON-encode a value as a literal inside <script>, escaping the sequences
        # that could otherwise break out of the tag. Both payloads are
        # host-configured, not request input, but the injection stays safe regardless.
        def json_literal(value)
          ::JSON.generate(value).gsub(/[<>&]/) { |c| format('\u%04x', c.ord) }
        end

        def fetch_vite_dev_shell
          uri = ::URI.parse(Shell.vite_dev_url)
          rewrite_dev_asset_urls(::Net::HTTP.get(uri))
        rescue ::StandardError => e
          raise "Wurk dashboard: cannot reach Vite dev server at #{Shell.vite_dev_url} " \
                "(#{e.class}: #{e.message}). Run `bin/rake frontend:dev` from the gem root, or `bin/dev`, " \
                'with the same VITE_PORT.'
        end

        # The shell's entry URLs (`src="/wurk-assets/@vite/client"`,
        # `src="/wurk-assets/src/main.tsx"`) are base-absolute, but the page is
        # served from the host origin (e.g. :3000), where that path only maps to the
        # built bundle. Point them back at the Vite dev server so the browser loads
        # the modules + HMR client straight from Vite (CORS-enabled in dev). Vite's
        # `server.origin` covers runtime-generated asset URLs but not these entry
        # tags, so rewrite them here.
        def rewrite_dev_asset_urls(html)
          html.gsub(/(["'])#{::Regexp.escape(Shell.vite_asset_base)}/, "\\1#{Shell.vite_dev_url}")
        end

        def read_built_index
          path = ::File.join(::Wurk::Web::AssetMount::DEFAULT_ROOT, INDEX_FILE)
          unless ::File.exist?(path)
            raise "Wurk dashboard: precompiled SPA index.html missing at #{path}. " \
                  'Run `bin/rake frontend:build`.'
          end
          ::File.read(path).gsub(RELATIVE_ASSET_URL) { "#{::Regexp.last_match(1)}#{@asset_base}/" }
        end
      end
    end
  end
end
