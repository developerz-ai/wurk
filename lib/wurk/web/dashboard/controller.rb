# frozen_string_literal: true

require 'json'
require 'rack'

module Wurk
  class Web
    module Dashboard
      # The slice of the ActionController interface the dashboard's shared
      # actions use (Dashboard::ApiActions, ProfileActions, ExtensionActions),
      # over plain Rack, so `run Sidekiq::Web` serves the same dashboard as the
      # engine without Rails (CLAUDE.md: standalone mode never loads the
      # engine). The engine's controllers include the same action modules and
      # get these methods from ActionController instead.
      class Controller
        # `params[:name]` and `params['name']` alike, as ActionController's.
        class Params < ::Hash
          def [](key) = super(key.to_s)
          def key?(key) = super(key.to_s)
          def fetch(key, *, &) = super(key.to_s, *, &)
        end

        # The request readers the actions call, under ActionDispatch's names.
        class Request < ::Rack::Request
          def headers = Headers.new(env)
          def get_header(name) = env[name]
          def content_security_policy_nonce = nil
        end

        # `request.headers['Sec-Fetch-Site']` reads `HTTP_SEC_FETCH_SITE`.
        Headers = Struct.new(:env) do
          def [](name) = env["HTTP_#{name.upcase.tr('-', '_')}"]
        end

        Response = Struct.new(:headers)

        JSON_TYPE = 'application/json; charset=utf-8'

        # Rails puts these on the engine's answers. Without the first, a page on
        # another site can frame the dashboard and have its visitor click in it.
        BROWSER_HEADERS = { 'x-frame-options' => 'SAMEORIGIN', 'x-content-type-options' => 'nosniff' }.freeze

        # What Rack raises for a query string or form body it cannot parse, and
        # JSON for its own.
        UNPARSEABLE = [::JSON::ParserError, ::ArgumentError, ::TypeError, ::RangeError, ::EOFError].freeze

        class << self
          def before_action(name)
            before_actions << name
          end

          def before_actions
            @before_actions ||= superclass.respond_to?(:before_actions) ? superclass.before_actions.dup : []
          end

          # A Rack triple for `action`, with `path_params` from the route.
          def call(env, action, path_params = {})
            new(env, path_params).dispatch(action)
          end
        end

        attr_reader :request, :response

        def initialize(env, path_params)
          @request = Request.new(env)
          @response = Response.new({})
          @path_params = path_params
          @result = nil
        end

        def params
          @params ||= utf8!(Params.new.merge!(request_params.transform_keys(&:to_s))
                                      .merge!(@path_params.transform_keys(&:to_s)))
        end

        def dispatch(action)
          self.class.before_actions.each do |name|
            send(name)
            return @result if @result
          end
          public_send(action)
          @result || head(:no_content)
        rescue ::Wurk::Api::Pagination::BadParam => e
          @result = nil
          render json: { error: e.message }, status: :bad_request
        rescue *::Wurk::Configuration::REDIS_ERROR_CLASSES => e
          ::Wurk.logger.warn("wurk web: redis unavailable (#{e.class}: #{e.message})")
          @result = nil
          render json: { error: 'redis_unavailable' }, status: :service_unavailable
        end

        def logger = ::Wurk.logger

        # A host's Rack session middleware supplies the hash; without it the
        # endpoint can still write a pick for this request harmlessly.
        def session = (@request.env['rack.session'] ||= {})

        private

        def render(json: nil, html: nil, body: nil, status: 200, content_type: nil, layout: nil) # rubocop:disable Lint/UnusedMethodArgument -- ActionController's keyword
          if json
            finish(status, content_type || JSON_TYPE, Dashboard.json(json))
          else
            finish(status, content_type || 'text/html; charset=utf-8', (html || body).to_s)
          end
        end

        def head(status)
          finish(status, nil, '')
        end

        def redirect_to(url, allow_other_host: false) # rubocop:disable Lint/UnusedMethodArgument -- ActionController's keyword
          response.headers['location'] = url.to_s
          finish(302, nil, '')
        end

        def send_data(data, type:, disposition: 'inline')
          response.headers['content-disposition'] = disposition
          finish(200, type, data.to_s)
        end

        def send_file(path, disposition: 'inline')
          send_data(::File.binread(path), type: ::Rack::Mime.mime_type(::File.extname(path.to_s)),
                                          disposition: disposition)
        end

        def finish(status, content_type, body)
          headers = BROWSER_HEADERS.merge(response.headers.transform_keys(&:downcase))
          headers['content-type'] = content_type if content_type
          @result = [::Rack::Utils.status_code(status), headers, [body]]
        end

        # Rack parses the query string and a form body; the SPA posts JSON. What
        # does not parse is refused, as ActionController refuses it: a body cut
        # short and read as empty would lose the filter, or the process, it named,
        # and the action would reach everything.
        def request_params
          form = request.params
          return form unless request.media_type == 'application/json'

          raw = request.body&.read.to_s
          parsed = raw.empty? ? {} : ::JSON.parse(raw)
          parsed.is_a?(::Hash) ? form.merge(parsed) : form
        rescue *UNPARSEABLE
          raise ::Wurk::Api::Pagination::BadParam, 'the request parameters could not be parsed'
        end

        def utf8!(params)
          name, = params.find { |_, value| [value].flatten.grep(::String).any? { |text| !text.valid_encoding? } }
          return params unless name

          raise ::Wurk::Api::Pagination::BadParam, "#{name.scrub} is not valid UTF-8"
        end
      end

      # JSON as ActiveSupport's encoder writes it for the payloads the
      # dashboard renders: a non-finite float is null rather than an
      # unparseable `NaN`, and a Time is ISO 8601.
      def self.json(value) = ::JSON.generate(encodable(value))

      def self.encodable(value)
        case value
        when ::Hash then value.to_h { |k, v| [k.to_s, encodable(v)] }
        when ::Array then value.map { |v| encodable(v) }
        when ::Float then value.finite? ? value : nil
        when ::Time then value.iso8601(3)
        else value
        end
      end
    end
  end
end
