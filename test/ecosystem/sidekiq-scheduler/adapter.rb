# frozen_string_literal: true

# Test-only: the suite's support files build a config of their own, with no queues,
# and put it in Sidekiq's private @config ivar.
require 'sidekiq'
require 'sidekiq/capsule'

module SchedulerSuiteConfig
  # Wurk refuses an empty queue list (docs/idea/parity-divergences.md, "An empty
  # queue list raises"), since a worker with none can never run a job. The suite's
  # config boots no worker.
  module EmptyQueues
    def queues=(list)
      Array(list).empty? ? @queues = [] : super
    end
  end
  Sidekiq::Capsule.prepend(EmptyQueues)

  # Where Wurk keeps what upstream keeps in that ivar.
  module ConfigIvar
    def instance_variable_set(name, value)
      Wurk.instance_variable_set(:@configuration, value) if name == :@config
      super
    end
  end
  Sidekiq.singleton_class.prepend(ConfigIvar)
end
Sidekiq.instance_variable_set(:@config, Sidekiq.default_configuration)

# Upstream's own home page, server-rendered with a tab per extension. Wurk's
# dashboard is a single-page app that draws its tabs from /api/meta.
RSpec.configure do |config|
  config.filter_run_excluding full_description: %r{GET / response body shows the recurring jobs tab}
end
