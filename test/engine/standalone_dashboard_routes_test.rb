# frozen_string_literal: true

require_relative '../engine_test_helper'
require 'wurk/web/dashboard/routes'

# The standalone mount (Wurk::Web::Dashboard::Routes) serves the dashboard's
# JSON API, profile and shell routes without Rails. Its table must stay the
# engine's: a route drawn in config/routes.rb and missing here works under
# `mount Wurk::Engine` and 404s under `run Sidekiq::Web`.
class StandaloneDashboardRoutesTest < Wurk::Test::EngineCase
  ENGINE_CONTROLLERS = %w[wurk/api wurk/profiles].freeze
  # The shell's other engine routes (root, the SPA catch-all) are HTML paths
  # handled by Routes.shell, not entries in the standalone table.
  ENGINE_SHELL_ACTIONS = %w[change_locale].freeze

  def test_the_standalone_table_is_the_engines_api_profile_and_shell_routes
    engine = ::Wurk::Engine.routes.routes.filter_map do |route|
      controller = route.defaults[:controller]
      action = route.defaults[:action]
      next unless ENGINE_CONTROLLERS.include?(controller) ||
                  (controller == 'wurk/dashboard' && ENGINE_SHELL_ACTIONS.include?(action))

      [route.verb, route.path.spec.to_s.delete_suffix('(.:format)'), action.to_sym]
    end
    standalone = ::Wurk::Web::Dashboard::Routes::TABLE.map do |verb, segments, _endpoint, action|
      [verb, "/#{segments.join('/')}", action]
    end

    assert_equal engine.sort, standalone.sort
  end
end
