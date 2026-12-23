# frozen_string_literal: true

# The suite never boots a worker. Asserts that a schedule set the way the gem's
# README says to is enqueued and run by real ones, and that its tab renders with a
# stylesheet that loads: requiring that tab, and its first line, both failed on Wurk
# while scheduling worked.

require 'sidekiq'
require 'sidekiq-scheduler'
require_relative '../boot_check_support'

BootCheck.load_into_worker

class BootCheckTick
  include Sidekiq::Job

  def perform = BootCheck.record(at: Time.now.to_f)
end

SCHEDULE = { 'boot_check' => { 'every' => '1s', 'class' => 'BootCheckTick' } }.freeze

Sidekiq.configure_server do |config|
  config.on(:startup) do
    Sidekiq.schedule = SCHEDULE
    SidekiqScheduler::Scheduler.instance.reload_schedule!
  end
end

def check_web_tab
  require 'rack'
  require 'sidekiq-scheduler/web'

  Sidekiq.schedule = SCHEDULE
  app = Rack::MockRequest.new(Sidekiq::Web.new)
  page = app.get('/recurring-jobs')
  stylesheet = page.body[/<link [^>]*href="([^"]+)"/, 1]
  return if page.ok? && page.body.include?('boot_check') && stylesheet && app.get(stylesheet).ok?

  abort "sidekiq-scheduler boot check: its tab answered #{page.status}, stylesheet #{stylesheet.inspect}"
end

check_web_tab if File.expand_path($PROGRAM_NAME) == File.expand_path(__FILE__)
BootCheck.drive(__FILE__, 'sidekiq-scheduler') { BootCheck.rows.size >= 2 }
