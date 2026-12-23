# frozen_string_literal: true

# The suite's workers boot no app and no swarm. Asserts that real ones report a job's
# progress and end, that `.stop!` ends a running job without a retry, and that the
# gem's tab lists it.

require 'sidekiq'
require 'sidekiq-status'
require_relative '../boot_check_support'

BootCheck.load_into_worker

class BootCheckStatusJob
  include Sidekiq::Job
  include Sidekiq::Status::Worker

  # `at` raises once the job is told to stop.
  def perform(endless)
    at 50, 'halfway'
    while endless
      sleep 0.05
      at 50, 'halfway'
    end
    BootCheck.record(finished: jid)
  end
end

Sidekiq.configure_client { |config| Sidekiq::Status.configure_client_middleware(config) }
Sidekiq.configure_server do |config|
  Sidekiq::Status.configure_client_middleware(config)
  Sidekiq::Status.configure_server_middleware(config)
end

def tab_lists?(jid)
  require 'rack'
  require 'sidekiq-status/web'

  page = Rack::MockRequest.new(Sidekiq::Web.new).get('/statuses')
  page.ok? && page.body.include?(jid)
end

BootCheck.drive(__FILE__, 'sidekiq-status') do
  next false unless Sidekiq::ProcessSet.new.size.positive?

  @done ||= BootCheckStatusJob.perform_async(false)
  @stopped ||= BootCheckStatusJob.perform_async(true)
  Sidekiq::Status.stop!(@stopped) if Sidekiq::Status.message(@stopped) == 'halfway'
  next false unless Sidekiq::Status.complete?(@done) && Sidekiq::Status.stopped?(@stopped)

  passed = BootCheck.rows == [{ 'finished' => @done }] && Sidekiq::RetrySet.new.none? &&
           [@done, @stopped].all? { |jid| tab_lists?(jid) }
  @done = @stopped = nil if passed
  passed
end
