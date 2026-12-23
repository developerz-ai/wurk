# frozen_string_literal: true

# The real sidekiq-cron gem (this harness's bundle) and wurk's native
# Sidekiq::Cron (native_peer.rb, in wurk's own bundle, with no gem) against one
# Redis. A fleet mid-rollout runs both, so each has to read the other's entries,
# honour the other's enable/disable, and never fire an occurrence the other
# already fired. Also: with the gem bundled, wurk's native code never loads.
#
# Run under the harness bundle: BUNDLE_GEMFILE=test/ecosystem/sidekiq-cron/Gemfile
#   ECOSYSTEM_CHECKOUT=<checkout> REDIS_URL=<private server>/15 bundle exec ruby interop.rb

require 'json'
require 'open3'
require 'sidekiq'
require 'sidekiq-cron'
require 'sidekiq/cron/web'
require_relative '../boot_check_support'

module Interop
  WURK_ROOT = File.expand_path('../../..', __dir__)
  QUEUE = 'interop'
  # Every distinct schedule shape one adopter's production file uses, plus names,
  # aliases and a zone with DST.
  CRONS = [
    '*/5 * * * * America/Caracas', '0 6 * * * America/Caracas', '5-55/10 * * * * America/Caracas',
    '0 9 * * 1-5 America/Caracas', '0 0,6,12,18 * * * America/Caracas', '37 */4 * * * America/Caracas',
    '15,45 * * * * America/Caracas', '0 3 * * 0 America/Caracas', '0 3 * * * America/Bogota',
    '5 * * * * America/New_York', '30 1 * * * America/New_York', '0 8 * * mon-fri', '0 0 1 jan,jul *',
    '@daily', '@hourly America/Caracas', '0 3 1 * *', '* * * * *', '30 2 * * * America/New_York',
    '00 09 * * * America/New_York', '0 0 9 * * *', '0 0 L * * America/New_York', '0 0 -7-L * *', '0 9 1,L * *',
    '0 5 * * mon#1 America/New_York', '0 7 * * fri#-1', '0 7 * * 5#L', '0 23 * * mon#2,tue', '0 12 15 * 1#1'
  ].freeze
  # Pools a random schedule is drawn from, field by field. Left out, because fugit
  # does something its documentation does not say and wurk does not copy: a day of the
  # month written as all of them (EVERY_DAY_SPELLED_OUT), a weekday
  # `a/b` (`1/2` is read as `1`), the 31st beside a month and a weekday (the 30-day
  # months lose their weekdays too), and Lord Howe, whose half-hour clock change
  # costs fugit the first runs of the day after.
  EVERY_DAY_SPELLED_OUT = %w[*/1 1-31 1/1].freeze
  FIELDS = [
    %w[* 0 30 */5 */15 05 7 0,30 10-20 5/20 1-59/7], %w[* * 0 1 02 3 1,2 */2 */6 9-17 0-3 23 8/4],
    %w[* * * * * 1 15 1,15 */2 1-7 28-31 L -7-L 1,L], %w[* * * * * * jan 3,11 */3 mar-nov],
    %w[* * * * * 1-5 mon sun 0 7 5-7 sat,sun */2 1#1 mon#2 fri#-1 5#L mon#2,tue]
  ].freeze
  ZONES = %w[America/New_York Europe/Berlin UTC Asia/Kolkata Australia/Adelaide Pacific/Auckland].freeze
  RANDOM_CRONS = 60
  TIMES_PER_CRON = 2
  # Around both 2026 US clock changes (America/New_York), and ordinary offsets.
  TIMES = [Time.utc(2026, 3, 8, 6), Time.utc(2026, 11, 1, 4)].flat_map do |base|
    [0, 0.5, 1, 59, 61, 3599, 3600.7, 5400, 7200, 9000, 26 * 3600, 40 * 86_400].map { |offset| base.to_i + offset }
  end.freeze

  class Failure < StandardError; end

  module_function

  def check(label, expected, actual)
    raise Failure, "#{label}: expected #{expected.inspect}, got #{actual.inspect}" unless expected == actual

    puts "  ok  #{label}"
  end

  def peer
    @peer ||= begin
      env = { 'BUNDLE_GEMFILE' => File.join(WURK_ROOT, 'Gemfile'), 'REDIS_URL' => ENV.fetch('REDIS_URL'),
              'BUNDLE_IGNORE_CONFIG' => nil, 'BUNDLE_PATH' => nil, 'RUBYOPT' => nil }
      script = File.join(__dir__, 'native_peer.rb')
      Bundler.with_unbundled_env { Open3.popen2(env, 'bundle', 'exec', 'ruby', script, chdir: WURK_ROOT) }
    end
  end

  def native(command, **args)
    stdin, stdout, = peer
    stdin.puts(JSON.generate(op: command, args: args))
    reply = JSON.parse(stdout.gets || raise(Failure, "native peer exited during #{command}"))
    raise Failure, "native #{command}: #{reply['error']}" if reply.key?('error')

    reply['ok']
  end

  def gem_job(name) = Sidekiq::Cron::Job.find(name)
  def gem_fired?(name, at) = !gem_job(name).test_and_enqueue_for_time!(Time.at(at).utc).nil?
  def queued = Sidekiq.redis { |c| c.call('LLEN', "queue:#{QUEUE}") }

  def entry(cron = '*/5 * * * * America/Caracas', **extra)
    { 'cron' => cron, 'class' => 'InteropTick', 'queue' => QUEUE, 'active_job' => false,
      'description' => 'interop', 'args' => [10] }.merge(extra.transform_keys(&:to_s))
  end

  # The load path finds the gem's copies first here, so wurk's same-named entry
  # files are loaded by path too: each must hand off to the gem.
  def stands_down
    %w[sidekiq-cron.rb sidekiq/cron.rb sidekiq/cron/web.rb].each { |file| require File.join(WURK_ROOT, 'lib', file) }
    check('Sidekiq::Cron::Job is the gem', true,
          Sidekiq::Cron::Job.instance_method(:save).source_location.first.start_with?(ENV.fetch('ECOSYSTEM_CHECKOUT')))
    check('wurk native sidekiq-cron not loaded', nil, defined?(Wurk::SidekiqCron))
    check('wurk registered no autoload for Sidekiq::Cron', nil, Sidekiq.autoload?(:Cron))
    launcher = Sidekiq::Launcher.new(Sidekiq.default_configuration)
    check('wurk launcher builds no native cron poller', nil, launcher.sidekiq_cron_poller)
  end

  def keyspace
    Sidekiq::Cron::Job.load_from_hash!({ 'from_gem' => entry }, source: 'schedule')
    native(:load, schedule: { 'from_gem' => entry, 'from_native' => entry })
    gem_side = Sidekiq.redis { |c| c.call('HGETALL', Sidekiq::Cron::Job.redis_key('from_gem')) }
    native_side = native(:hash, name: 'from_native')
    check('native writes the gem hash fields', gem_side.keys.sort, native_side.keys.sort)
    check('native writes the gem hash values', gem_side.except('name', 'last_enqueue_time'),
          native_side.except('name', 'last_enqueue_time'))
    check('the gem reads a native entry', [true, 'enabled', QUEUE, [10]],
          gem_job('from_native').then { |j| [j.valid?, j.status, j.queue_name_with_prefix, j.args] })
  end

  def status
    gem_job('from_gem').disable!
    check('disabled by the gem, disabled for native', 'disabled', native(:status, name: 'from_gem'))
    native(:enable, name: 'from_gem')
    check('enabled by native, enabled for the gem', 'enabled', gem_job('from_gem').status)
    native(:disable, name: 'from_native')
    Sidekiq::Cron::Job.load_from_hash!({ 'from_gem' => entry, 'from_native' => entry('0 6 * * * America/Caracas') },
                                       source: 'schedule')
    check('disabled by native, still disabled after the gem reloads an edited schedule', 'disabled',
          gem_job('from_native').status)
    native(:load, schedule: { 'from_gem' => entry, 'from_native' => entry('0 7 * * * America/Caracas') })
    check('and after native reloads it', 'disabled', gem_job('from_native').status)
  end

  def slots
    CRONS.each do |cron|
      expected = gem_slots(cron, TIMES)
      check("same occurrence as fugit for #{cron.inspect}", expected, native(:slots, cron: cron, times: TIMES))
    end
  end

  def gem_slots(cron, times)
    gem_entry = Sidekiq::Cron::Job.new('name' => 'slots', 'cron' => cron, 'class' => 'InteropTick')
    times.map do |t|
      at = Time.at(t).utc
      [gem_entry.formatted_last_time(at), gem_entry.formatted_enqueue_time(at)]
    end
  end

  # The same comparison over schedules nobody picked, seeded so a failure repeats.
  # One fugit refuses (31 February) has no gem behaviour to match.
  def random_slots
    random = Random.new(20_261_223)
    crons = Array.new(RANDOM_CRONS) { [*FIELDS, ZONES].map { |pool| pool.sample(random: random) }.join(' ') }.uniq
    crons.select! { |cron| Fugit.parse_cron(cron) }
    mismatches = crons.reject do |cron|
      times = TIMES.sample(TIMES_PER_CRON, random: random)
      gem_slots(cron, times) == native(:slots, cron: cron, times: times)
    end
    check("same occurrences as fugit for #{crons.size} random schedules", [], mismatches)
  end

  # The documented difference: beside a weekday, fugit reads a day of the month that
  # covers them all as no restriction, and wurk as one, so either day matches.
  def every_day_spelled_out
    EVERY_DAY_SPELLED_OUT.each do |days|
      cron = "0 0 #{days} * 1 UTC"
      check("fugit runs #{cron.inspect} on Mondays", gem_slots('0 0 * * 1 UTC', TIMES), gem_slots(cron, TIMES))
      check("native runs #{cron.inspect} every day", native(:slots, cron: '0 0 * * * UTC', times: TIMES),
            native(:slots, cron: cron, times: TIMES))
    end
  end

  # Both sides offered the same occurrences; the queue gets one push each.
  def fires_once
    Sidekiq::Cron::Job.destroy_all!
    Sidekiq.redis { |c| c.call('DEL', "queue:#{QUEUE}") }
    Sidekiq::Cron::Job.load_from_hash!({ 'every_minute' => entry('* * * * *') }, source: 'schedule')
    start = (Time.now.to_i / 60 * 60) + 3600
    pushes = (1..6).sum do |minute|
      at = start + (minute * 60) + 2
      native_first = minute.odd?
      first = native_first ? native(:fire, name: 'every_minute', at: at) : gem_fired?('every_minute', at)
      second = native_first ? gem_fired?('every_minute', at) : native(:fire, name: 'every_minute', at: at)
      check("minute #{minute}: the side asked first fires, the other does not", [true, false], [first, second])
      1
    end
    check('six occurrences, six jobs', pushes, queued)
  end

  # Real pollers, real clock: both poll right after a minute boundary.
  def pollers_fire_once
    Sidekiq::Cron::Job.destroy_all!
    Sidekiq.redis { |c| c.call('DEL', "queue:#{QUEUE}") }
    sleep(1) until Time.now.sec.between?(5, 50)
    Sidekiq::Cron::Job.load_from_hash!({ 'every_minute' => entry('* * * * *') }, source: 'schedule')
    sleep(0.2) until Time.now.sec.between?(2, 4)
    gem_poller = Sidekiq::Cron::Poller.new(Sidekiq.default_configuration)
    6.times do
      native(:poll)
      gem_poller.enqueue
    end
    check('one minute, both pollers, one job', 1, queued)
  end

  def run
    puts 'sidekiq-cron interop (gem vs native, one Redis):'
    stands_down
    BootCheck.flush_harness_db
    native(:ready)
    %i[keyspace status slots random_slots every_day_spelled_out fires_once pollers_fire_once].each { |step| send(step) }
    puts 'sidekiq-cron interop: passed'
  rescue Failure => e
    warn "sidekiq-cron interop FAILED: #{e.message}"
    exit 1
  ensure
    peer.first.close if @peer
  end
end

Sidekiq.logger.level = Logger::WARN
Sidekiq::Cron.configure { |c| c.reschedule_grace_period = 300 }

class InteropTick
  include Sidekiq::Job
end

Interop.run
