# frozen_string_literal: true

# erb and cgi are required by #call, the single entry point every extension
# request comes through, rather than here: together with the `cgi` erb drags in
# they are ~40ms of the ~220ms `require "wurk"` costs, and they are reachable
# only from a host that has actually registered a Web extension. A worker
# process — which loads this file because `wurk.rb` loads the web layer — never
# renders anything. `require` is idempotent, so this is a $LOADED_FEATURES
# lookup per request after the first.
require_relative 'helpers'
require_relative 'paginator'

module Wurk
  class Web
    # Server-side renderer for third-party Web extensions (spec §25, #187).
    #
    # Sidekiq extensions register Sinatra-style routes + ERB views via
    # `Sidekiq::Web.register(Ext, name:, tab:, index:, root_dir:, asset_paths:)`,
    # where `Ext.registered(app)` calls `app.get "/path" do … end` and
    # `app.helpers SomeModule`. wurk's dashboard is a SolidJS SPA with no Sinatra
    # render path, so this module provides a minimal, Sidekiq-Web-compatible
    # renderer: it captures the routes, runs the matched block in an `Action`
    # context (a `WebHelpers` subset, upstream's Action surface, and the ext's
    # own helpers), and returns the response for the SPA's Extension page to
    # embed.
    #
    # It does NOT depend on the `sidekiq` gem — extensions registered through
    # wurk's own `Sidekiq::Web.register` alias render unchanged.
    module Extension
      # Captures the routes + helpers an extension declares in `registered`.
      # Quacks like the slice of `Sidekiq::Web::Application` extensions touch.
      class App
        attr_reader :routes, :helper_modules, :helper_blocks

        HTTP_METHODS = %i[get post put patch delete head].freeze

        def initialize
          @routes = [] # [[method_string, Route, block], …]
          @helper_modules = []
          @helper_blocks = []
        end

        HTTP_METHODS.each do |verb|
          define_method(verb) do |path, &block|
            route(verb, path, &block)
          end
        end

        def route(*methods, path, &block)
          matcher = Route.new(path)
          methods.each { |method| @routes << [method.to_s.upcase, matcher, block] }
        end

        def match(env)
          require 'cgi'
          @routes.each do |method, route, block|
            next unless method == env['REQUEST_METHOD']

            params = route.match(env['PATH_INFO'])
            next unless params

            context = env.fetch('wurk.ext.context', {})
            ext = context.fetch(:ext, {}).merge(helpers: { modules: helper_modules, blocks: helper_blocks })
            return Action.new(env: env, route_params: params, block: block, ext: ext,
                              mount: context[:mount], embed: context.fetch(:embed, true))
          end
          nil
        end

        def route?(method, path)
          @routes.any? { |verb, route, _block| verb == method && route.match(path) }
        end

        # Sidekiq extensions add helpers via `app.helpers(Mod)` and/or a block.
        def helpers(*mods, &block)
          @helper_modules.concat(mods)
          @helper_blocks << block if block
          self
        end

        # Sinatra settings calls some extensions make — accepted no-op.
        def set(*); end
        def settings = self
        def configure(*) = (yield self if block_given?)
      end

      # Compiles a Sinatra-style path ("/locks/:digest") into a matcher that
      # extracts Symbol-keyed route params. A trailing "*" matches the rest.
      class Route
        NAMED = %r{/([^/]*):([^./:$]+)}

        attr_reader :path

        def initialize(path)
          @path = path.to_s
          @keys = []
          @regex = compile(@path)
        end

        # Returns a `{key => value}` Hash of route params, or nil if no match.
        def match(path)
          m = @regex.match(path)
          return nil unless m

          @keys.each_with_index.to_h { |k, i| [k, m[i + 1] && CGI.unescape(m[i + 1])] }
        end

        private

        def compile(path)
          return /\A#{::Regexp.escape(path[0..-2])}.*\z/ if path.end_with?('*')

          %r{\A#{escaped_pattern(path)}/?\z}
        end

        # Escape every literal fragment so route text like ".json" or "+"
        # matches itself instead of acting as a regex metacharacter.
        def escaped_pattern(path)
          pattern = +''
          pos = 0
          path.scan(NAMED) { pos = append_param(pattern, path, pos, ::Regexp.last_match) }
          pattern << ::Regexp.escape(path[pos..])
        end

        def append_param(pattern, path, pos, match)
          @keys << match[2].to_sym
          pattern << ::Regexp.escape(path[pos...match.begin(0)]) << "/#{::Regexp.escape(match[1])}([^/?#]+)"
          match.end(0)
        end
      end

      # Per-request render context: instance-evals a matched route block, then
      # renders ERB with the block's ivars + helpers in scope.
      class Action
        include Helpers
        include Paginator

        # Redirect signal carried out of a route block via throw/catch.
        # `external` marks `redirect_to` (upstream's off-site redirect), which
        # skips the mount rewrite `redirect` gets.
        Redirect = ::Struct.new(:location, :external)

        JSON_HEADERS = { 'Content-Type' => 'application/json', 'Cache-Control' => 'private, no-store' }.freeze
        TEXT_HEADERS = { 'Content-Type' => 'text/plain' }.freeze

        def initialize(env:, route_params:, ext:, mount:, embed: true, block: nil)
          @block = block
          @env = env
          @request = ::Rack::Request.new(env)
          @route_params = route_params
          @mount = mount.to_s
          @embed = embed
          @subpath = env['wurk.ext.subpath']
          assign_ext(ext)
          extend_helpers(ext[:helpers])
        end

        # The built-in partials extension views render by name.
        BUILTIN_VIEWS = ::File.expand_path('views', __dir__)

        attr_accessor :env, :block
        attr_reader :request

        def params = @params ||= symbolize(@request.params).merge(@route_params)
        def url_params(key) = @request.params[key.to_s]
        def route_params(key = nil) = key ? @route_params[key.to_sym] : @route_params
        def session = (@env['rack.session'] ||= {})
        def logger = ::Wurk.logger
        def config = ::Wurk::Web.config
        def redirect(location) = throw(:halt, Redirect.new(location, false))
        def redirect_to(url) = throw(:halt, Redirect.new(url, true))
        def header(key, value) = (response_headers[key.to_s] = value.to_s)
        def response_headers = (@response_headers ||= {})

        # Upstream: `throw :halt, [code, text/plain, [code.to_s]]`.
        def halt(res) = throw(:halt, [res, TEXT_HEADERS.dup, res.to_s])

        # A route block that returns this Rack triple is served as JSON.
        def json(payload) = [200, JSON_HEADERS.dup, ::JSON.generate(payload)]

        # Back to the page the form was posted from. Standalone, that is the
        # same-origin Referer like upstream; embedded, the Referer is the SPA's
        # own URL, so the extension's index is the only page we can name.
        def reload_page
          redirect(reload_location)
        end

        # Render an ERB template. `content` is either the template String (the
        # common path — the ext's own helper reads the file) or a Symbol naming
        # a `*.erb` under the ext's root_dir/views, or a built-in partial.
        def erb(content, options = {})
          template = content.is_a?(::Symbol) ? read_view(content) : utf8(content.to_s)
          ::ERB.new(template, trim_mode: '-').result(view_binding(options[:locals]))
        end

        def render(engine, content, options = {})
          raise ::ArgumentError, "Only erb templates are supported (got #{engine.inspect})" unless engine == :erb

          erb(content, options)
        end

        # Run the route block in this context. Returns the rendered String, a
        # Redirect, or a Rack triple from `halt`/`json`/the block itself.
        def run(block = @block)
          catch(:halt) { instance_exec(&block) }
        end

        # What the view queued for `<head>`. The page is a fragment with no head
        # of its own, so the renderer puts it in front.
        def head_html = @head_tags&.join.to_s

        private

        # Split from `initialize` so the constructor stays inside the ABC budget.
        def assign_ext(ext)
          @ext_name = ext[:name].to_s
          @ext_index = Array(ext[:index]).first.to_s
          @root_dir = ext[:root_dir]
          @ext_strings = ext[:strings]
        end

        def reload_location
          return @ext_index if @embed

          referer = @request.referer.to_s
          base = "#{@request.base_url}/"
          referer.start_with?(base) ? referer.delete_prefix(@request.base_url) : "#{@mount}/"
        end

        def read_view(name)
          dirs = [@root_dir && ::File.join(@root_dir, 'views'), BUILTIN_VIEWS].compact
          path = dirs.map { |dir| ::File.join(dir, "#{name}.erb") }.find { |file| ::File.file?(file) }
          raise ::ArgumentError, "extension #{@ext_name} has no view #{name}" unless path

          ::File.read(path, encoding: ::Encoding::UTF_8)
        end

        # An extension that reads its own view file gets it tagged with the
        # locale's encoding, which under LANG=C is US-ASCII whatever is in it.
        def utf8(template)
          return template unless template.encoding == ::Encoding::US_ASCII

          template.dup.force_encoding(::Encoding::UTF_8)
        end

        # A binding of its own, so a view sees its locals and not this method's.
        def view_binding(locals)
          scope = binding
          locals&.each { |name, value| scope.local_variable_set(name, value) }
          scope
        end

        def extend_helpers(helpers)
          Array(helpers && helpers[:modules]).each { |mod| extend(mod) }
          Array(helpers && helpers[:blocks]).each { |blk| instance_eval(&blk) if blk }
        end

        def symbolize(hash) = hash.to_h.transform_keys(&:to_sym)
      end

      # A scheme ("https:", "javascript:") or a scheme-relative "//" — which
      # browsers also spell `/\` or `\\` — names somewhere off this host.
      OFF_SITE = %r{\A(?:[a-z][a-z0-9+.-]*:|[/\\]{2})}i

      RACK_TRIPLE = ->(r) { r.is_a?(::Array) && r.size == 3 && r[0].is_a?(::Integer) }

      # Ties it together: finds a registered extension by name, captures its
      # routes once (`registered(app)`), matches the request, and renders.
      class Renderer
        class << self
          # @return [Array(Integer, Hash, String)] Rack-ish [status, headers,
          #   body] — 200 HTML, 302 redirect, 404, whatever triple the route
          #   built with `halt`/`json`, or the render-error 500 when the
          #   extension's `registered(app)` itself raised — or nil when no
          #   extension with `name` is registered (so the engine can fall
          #   through).
          # `embed: true` (the engine's ext/:name/* endpoint) rewrites links
          # and redirects into the embed URL space; `embed: false` (the
          # standalone `run Sidekiq::Web` Rack app, #204) leaves the
          # extension's own route paths as the URL space, like upstream.
          # The keywords are request facts (name/verb/path/env) plus URL-space
          # (mount/embed); bundling them would just rename the list.
          def call(name:, method:, subpath:, env:, mount:, embed: true)
            ext = registered_extension(name)
            return nil unless ext

            require 'erb'
            require 'cgi'

            # Registration failures are cached and reported per request, without
            # serving any routes captured before the failure.
            captured_app(ext)
            if (registration_error = ext[:_registration_error])
              ::Wurk.configuration.handle_exception(registration_error, context: 'web-extension-registration')
              return [500, html_headers, 'Extension render error (see server logs)']
            end

            env['wurk.ext.subpath'] = subpath
            render(ext, env.merge('REQUEST_METHOD' => method.to_s.upcase, 'PATH_INFO' => subpath),
                   { mount: mount, embed: embed })
          end

          # Whether a registered extension answers this verb and path. Pure routing:
          # nothing runs, so it is safe ahead of the authorization gates.
          def route?(method, path) = ::Wurk::Web.config.extensions.any? { |ext| answers?(ext, method, path) }

          # The same of one extension. None that failed to register does.
          def answers?(ext, method, path)
            require 'cgi'
            app = captured_app(ext)
            !ext[:_registration_error] && app.route?(method, path)
          end

          # `[absolute_path, cache_for_seconds]` of an asset under the
          # extension's asset_paths, or nil if the extension/file isn't found.
          # The expand_path prefix check rejects `../` traversal out of the dir.
          def asset_file(name, file)
            ext = registered_extension(name)
            return nil unless ext

            Array(ext[:asset_paths]).each do |dir|
              base, served = asset_dirs(ext, dir.to_s)
              path = ::File.expand_path(::File.join(base, file.to_s))
              next unless path.start_with?("#{served}/") && ::File.file?(path)

              return [path, ext[:cache_for] || 86_400]
            end
            nil
          end

          private

          # The folder a URL is read from, and the one it must stay in. Upstream's
          # `asset_paths: ["css"]` names a folder of `<root_dir>/assets/<name>`, and it
          # stays part of the URL (`css/app.css`). An absolute entry, or any entry
          # without a `root_dir`, is served as the root itself.
          def asset_dirs(ext, dir)
            return [::File.expand_path(dir)] * 2 if ext[:root_dir].nil? || dir.start_with?('/')

            base = ::File.join(ext[:root_dir], 'assets', ext[:name].to_s)
            [base, ::File.expand_path(dir, base)]
          end

          def registered_extension(name)
            ::Wurk::Web.config.extensions.find { |e| e[:name].to_s == name.to_s }
          end

          # `ctx` is `{ mount:, embed: }` — the URL-space the response renders
          # into (engine embed vs standalone root).
          def render(ext, env, ctx)
            context = ctx.merge(ext: ext.merge(strings: strings_for(ext)))
            action = captured_app(ext).match(env.merge('wurk.ext.context' => context))
            unless action
              return [404, html_headers,
                      "No #{env['REQUEST_METHOD']} route #{env['PATH_INFO']} in extension #{ext[:name]}"]
            end

            respond(action.run, action, ext, ctx)
          rescue ::StandardError => e
            ::Wurk.configuration.handle_exception(e, context: 'web-extension-render')
            # Message stays server-side (handle_exception logs it): exception
            # text can carry file paths or Redis connection details, and every
            # dashboard viewer sees this body.
            [500, html_headers, 'Extension render error (see server logs)']
          end

          def respond(result, action, ext, ctx)
            case result
            when Action::Redirect
              [302, { 'Location' => redirect_target(result, ext, ctx, action.request) }, '']
            when RACK_TRIPLE
              status, headers, body = result
              [status.to_i, action.response_headers.merge(headers.to_h), body_string(body)]
            else
              [200, action.response_headers.merge(html_headers), "#{action.head_html}#{result}"]
            end
          end

          def body_string(body)
            return body.to_s unless body.respond_to?(:each)

            (+'').tap { |out| body.each { |chunk| out << chunk.to_s } }
          end

          # Capture the ext's routes/helpers once; memoize on the config entry.
          # `registered(app)` raising must neither repeat nor escape: the App is
          # assigned unconditionally (`||=` aborts on a raise, leaving nothing
          # cached), and the failure is parked on the ext for Renderer.call to
          # report as the controlled 500.
          def captured_app(ext)
            app = ext[:_app]
            return app if app

            app = App.new
            run_registered(ext, app)
            ext[:_app] = app
          end

          def run_registered(ext, app)
            ext[:extension].registered(app) if ext[:extension].respond_to?(:registered)
          rescue ::StandardError => e
            ext[:_registration_error] = e
          end

          # An ext's redirect target is relative to its mount ("locks" → the
          # embed endpoint; standalone → the app root, where root_path-built
          # targets already carry the mount). `redirect` never leaves the host,
          # as upstream (which prepends base_url): an off-site or
          # scheme-relative target collapses to the ext's root so a
          # `redirect params[:back]` can't be turned into an open redirect.
          # `redirect_to` is upstream's explicit off-site call and passes
          # through standalone; embedded, the SPA fetches the response, so it
          # can't follow one either.
          def redirect_target(redirect, ext, ctx, request)
            loc = redirect.location.to_s.delete("\t\n\r").sub(/\A[\x00-\x20]+/, '')
            return loc if redirect.external && !ctx[:embed]

            loc = same_origin_path(loc, request)
            loc = '' if loc.match?(OFF_SITE)
            return embed_target(loc, "#{ctx[:mount]}/ext/#{ext[:name]}/") if ctx[:embed]

            loc.start_with?('/') ? loc : "#{ctx[:mount]}/#{loc}"
          end

          # `redirect "#{root_path}x"` already carries the embed base.
          def embed_target(loc, base)
            loc.start_with?(base) ? loc : "#{base}#{loc.sub(%r{\A/}, '')}"
          end

          def same_origin_path(loc, request)
            base = request.base_url
            loc == base || loc.start_with?("#{base}/") ? loc.delete_prefix(base) : loc
          end

          # The ext's own root_dir/locales plus every dir appended to
          # `config.locales` (the upstream protocol for extensions without a
          # root_dir — sidekiq-cron does `Sidekiq::Web.configure.locales <<
          # dir` inside `registered`, which `captured_app` has already run by
          # the time we land here).
          def strings_for(ext)
            ext.fetch(:_strings) do
              ext[:_strings] = locale_dirs(ext).each_with_object({}) do |dir, acc|
                file = ::File.join(dir.to_s, 'en.yml')
                acc.merge!(load_yaml(file)) if ::File.exist?(file)
              end
            end
          end

          def locale_dirs(ext)
            dirs = []
            dirs << ::File.join(ext[:root_dir], 'locales') if ext[:root_dir]
            dirs.concat(::Wurk::Web.config.locales)
            dirs.uniq
          end

          # A broken locale file must not take the dashboard down, but it must
          # not vanish either: the extension's strings fall back to their keys,
          # so say which file was skipped and why. `strings_for` memoizes, so
          # this logs once per extension.
          def load_yaml(file)
            require 'yaml'
            data = ::YAML.safe_load_file(file)
            data.is_a?(::Hash) ? (data.values.first || data) : {}
          rescue ::StandardError => e
            ::Wurk.logger.warn { "web extension: skipping locale file #{file}: #{e.class}: #{e.message}" }
            {}
          end

          def html_headers = { 'Content-Type' => 'text/html; charset=utf-8' }
        end
      end
    end
  end
end
