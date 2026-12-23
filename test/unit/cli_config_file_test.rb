# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require 'wurk/cli/config_file'

# What a mistake in config/wurk.yml says: the file, the key and the fix, as a
# StartupError, which the binaries print without a trace.
class CLIConfigFileTest < Wurk::Test::UnitCase
  def setup
    super
    @dir = Dir.mktmpdir('wurk-config-file')
    @path = File.join(@dir, 'wurk.yml')
    @app = File.join(@dir, 'app.rb')
    File.write(@app, '')
    @out = StringIO.new
    @cli = Wurk::CLI.new
    @cli.config = Wurk::Configuration.new
    @cli.config.logger = ::Logger.new(@out)
  end

  def teardown
    FileUtils.remove_entry(@dir)
    super
  end

  MISTAKES = {
    'broken YAML' => ["queues: [a\n", /invalid YAML: did not find expected .* at line \d+ column \d+/],
    'a list' => ["- a\n- b\n", /expected `key: value` settings, got \["a", "b"\]/],
    'a class YAML may not load' => ["concurrency: !ruby/object:Object {}\n", /Tried to load unspecified class: Object/],
    'an unknown alias' => ["queues: *nope\n", /.*nope/],
    'a word for concurrency' => ["concurrency: many\n", /concurrency: "many" is not a whole number above 0/],
    'a quoted concurrency' => ["concurrency: '5'\n", /concurrency: "5" is not a whole number above 0/],
    'a zero timeout' => ["timeout: 0\n", /timeout: 0 is not a valid value/],
    'a list for a timeout' => ["timeout: [1]\n", /timeout: \[1\] is not a valid value/],
    'a bad queue weight' => ["queues:\n  - [critical, x]\n",
                             /queues: queue weight must be a whole number: `\["critical", "x"\]`/],
    'capsules as a list' => ["capsules: [a]\n", /capsules: expected a name for each capsule, got \["a"\]/],
    'a capsule as a list' => ["capsules:\n  x: [a]\n", /capsules\.x: expected `queues:` and `concurrency:` under it/],
    'a capsule concurrency' => ["capsules:\n  x:\n    concurrency: '3'\n",
                                /capsules\.x\.concurrency: "3" is not a whole number above 0/],
    'a capsule queue weight' => ["capsules:\n  x:\n    queues: ['a,z']\n",
                                 /capsules\.x\.queues: queue weight must be a whole number: `a,z`/]
  }.freeze

  MISTAKES.each do |name, (yaml, message)|
    define_method("test_#{name.tr(' ', '_')}_names_the_file_and_the_key") do
      error = assert_raises(Wurk::CLI::StartupError) { parse(yaml) }

      assert_match(/\A#{Regexp.escape(@path)}: #{message.source}/, error.message)
    end
  end

  def test_a_missing_environment_variable_names_the_line
    error = assert_raises(Wurk::CLI::StartupError) { parse("concurrency: 2\ntag: <%= ENV.fetch('WURK_NO_SUCH') %>\n") }

    assert_equal %(#{@path}:2: key not found: "WURK_NO_SUCH"), error.message
  end

  # Code the file calls may have a bug of its own, and its trace says where.
  def test_any_other_error_in_the_erb_keeps_its_own_class_and_trace
    error = assert_raises(NoMethodError) { parse("tag: <%= nil.frobnicate %>\n") }

    assert(error.backtrace.any? { |frame| frame.start_with?("#{@path}:1") })
  end

  def test_a_flag_still_boots_past_a_bad_value_it_overrides
    parse("concurrency: many\nqueues:\n  - [critical, x]\n", '-c', '3', '-q', 'low')

    assert_equal 3, @cli.config.default_capsule.concurrency
    assert_equal %w[low], @cli.config.default_capsule.queues
  end

  # Boots, as it always has; as a String it made the drain on TERM raise.
  def test_a_quoted_timeout_is_a_number_by_the_time_it_is_used
    parse("timeout: '25'\n")

    assert_equal 25, @cli.config[:timeout]
  end

  def test_a_bad_flag_value_names_the_flag
    error = assert_raises(Wurk::CLI::StartupError) { parse("concurrency: 2\n", '-q', 'critical,x') }

    assert_equal '--queue: queue weight must be a whole number: `critical,x`', error.message
  end

  def test_a_bad_rails_max_threads_names_the_variable
    previous = ENV.fetch('RAILS_MAX_THREADS', nil)
    ENV['RAILS_MAX_THREADS'] = 'abc'
    error = assert_raises(Wurk::CLI::StartupError) { parse("queues: [a]\n") }

    assert_equal 'RAILS_MAX_THREADS: "abc" is not a number', error.message
  ensure
    ENV['RAILS_MAX_THREADS'] = previous
  end

  def test_a_misspelt_key_warns_with_the_file_the_key_and_the_suggestion_and_still_boots
    parse("conurrency: 9\nqueue: [a]\ncapsules:\n  slow:\n    queus: [b]\n")

    assert_includes @out.string, "#{@path}: `conurrency` is not a setting Wurk reads; did you mean `concurrency`?"
    assert_includes @out.string, "#{@path}: `queue` is not a setting Wurk reads; did you mean `queues`?"
    assert_includes @out.string, "#{@path}: `capsules.slow.queus` is not a setting Wurk reads; did you mean `queues`?"
    assert_equal %w[default], @cli.config.default_capsule.queues
  end

  def test_a_misspelt_key_in_the_environments_own_section_warns_too
    parse("production:\n  conurrency: 9\n", '-e', 'production')

    assert_includes @out.string, '`conurrency`'
  end

  # Settings published gems keep in this file, other environments' sections and
  # keys an app reads itself.
  NOT_OURS = %w[
    schedule scheduler enabled dynamic dynamic_every listened_queues_only rufus_scheduler_options cron
    cron_poll_interval cron_schedule_file failures_default_mode failures_max_count pidfile logfile daemon max_retries
    index limits blocking process_limits namespace redis url tls pool retry status_expiration expiration unique_jobs
    poll_interval history_retention statsd web sentry metrics development production staging test default
  ].freeze

  def test_keys_that_are_not_ours_are_never_remarked_on
    parse(NOT_OURS.map { |key| "#{key}: {}\n" }.join, '-e', 'none')

    assert_empty @out.string
  end

  # KEYS is written by hand. A setting read somewhere in lib/ and missing here
  # would be called a misspelling of its neighbour.
  def test_no_option_wurk_reads_is_taken_for_a_misspelling
    read = /(?:config|@options)(?:\[|\.(?:fetch|dig|key\?)\():([a-z_]+)/
    files = Dir[File.expand_path('../../lib/wurk/**/*.rb', __dir__)]
    keys = files.flat_map { |file| File.read(file).scan(read) }.flatten.uniq

    assert_operator keys.size, :>, 40, 'the scan must still find the options'
    File.write(@path, keys.map { |key| "#{key}: #{key == 'capsules' ? '{}' : 1}\n" }.join)
    Wurk::CLI::ConfigFile.new(@path, nil, @cli.config.logger).options

    assert_empty @out.string
  end

  private

  def parse(yaml, *flags)
    File.write(@path, yaml)
    @cli.parse(['-r', @app, '-C', @path, *flags])
  end
end
