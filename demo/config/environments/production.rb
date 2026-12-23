# frozen_string_literal: true

Rails.application.configure do
  config.cache_classes = true
  config.eager_load = true
  config.consider_all_requests_local = false
  config.log_level = :info
  $stdout.sync = true # a container's stdout is a pipe, and Ruby buffers those
  config.logger = ActiveSupport::Logger.new($stdout)
end
