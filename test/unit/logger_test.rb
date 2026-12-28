# frozen_string_literal: true

require_relative '../test_helper'

# Helpers shared between LoggerTest and LoggerEnvTest. ENV mutations are
# serialized via ENV_MUTEX so the env-touching class can still opt into the
# parallel runner without cross-test interference.
module LoggerTestHelpers
  ENV_MUTEX = Mutex.new

  private

  def format_with(formatter, severity, message)
    formatter.call(severity, Time.utc(2026, 1, 2, 3, 4, 5), nil, message)
  end

  def with_env(pairs)
    ENV_MUTEX.synchronize do
      old = pairs.transform_values { |_| nil }
      pairs.each_key { |k| old[k] = ENV.fetch(k, nil) }
      pairs.each { |k, v| ENV[k] = v }
      yield
    ensure
      old.each { |k, v| ENV[k] = v }
    end
  end
end

class LoggerTest < Wurk::Test::UnitCase
  include LoggerTestHelpers

  parallelize_me!

  def teardown
    Thread.current[Wurk::Context::KEY] = nil
  end

  def test_is_a_kind_of_stdlib_logger
    assert_kind_of ::Logger, Wurk::Logger.new(IO::NULL)
  end

  # --- Pretty formatter -------------------------------------------------

  def test_pretty_includes_iso8601_timestamp
    line = format_with(Wurk::Logger::Formatters::Pretty.new, 'INFO', 'start')

    assert_match(/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z/, line)
  end

  def test_pretty_includes_severity_pid_tid_and_message
    line = format_with(Wurk::Logger::Formatters::Pretty.new, 'INFO', 'start')

    assert_match(/INFO.*pid=#{::Process.pid}.*tid=[a-z0-9]+.*: start$/, line.chomp)
  end

  def test_pretty_formats_context_keys
    Wurk::Context.with(jid: 'abc', class: 'MyJob') do
      line = format_with(Wurk::Logger::Formatters::Pretty.new, 'INFO', 'done')

      assert_match(/jid=abc/, line)
      assert_match(/class=MyJob/, line)
    end
  end

  def test_pretty_joins_array_context_values_with_commas
    Wurk::Context.with(tags: %w[high billing]) do
      line = format_with(Wurk::Logger::Formatters::Pretty.new, 'INFO', 'x')

      assert_match(/tags=high,billing/, line)
    end
  end

  def test_pretty_omits_context_segment_when_empty
    line = format_with(Wurk::Logger::Formatters::Pretty.new, 'INFO', 'x')

    refute_match(/jid=/, line)
  end

  # --- WithoutTimestamp formatter --------------------------------------

  def test_without_timestamp_omits_timestamp
    line = format_with(Wurk::Logger::Formatters::WithoutTimestamp.new, 'INFO', 'x')

    refute_match(/\d{4}-\d{2}-\d{2}T/, line)
    assert_match(/pid=#{::Process.pid}/, line)
  end

  # --- Plain formatter (Sidekiq 8.0.8+, #6778) ---------------------------

  # Upstream's uncoloured Pretty: an app that sets it must not NameError.
  def test_plain_is_pretty_without_colour
    Thread.current[Wurk::Context::KEY] = { 'jid' => 'abc' }
    line = format_with(Sidekiq::Logger::Formatters::Plain.new, 'WARN', 'x')

    assert_equal "WARN 2026-01-02T03:04:05.000Z pid=#{::Process.pid} tid=#{Wurk::Component.tid} jid=abc: x\n", line
  end

  # --- JSON formatter ---------------------------------------------------

  def test_json_emits_newline_terminated_line
    line = format_with(Wurk::Logger::Formatters::JSON.new, 'INFO', 'start')

    assert_equal "\n", line[-1]
  end

  def test_json_payload_contains_msg_lvl_pid_and_ts
    parsed = ::JSON.parse(format_with(Wurk::Logger::Formatters::JSON.new, 'INFO', 'start'))
    expected = { 'msg' => 'start', 'lvl' => 'INFO', 'pid' => ::Process.pid }

    assert_equal expected, parsed.slice('msg', 'lvl', 'pid')
  end

  def test_json_payload_timestamp_is_iso8601
    parsed = ::JSON.parse(format_with(Wurk::Logger::Formatters::JSON.new, 'INFO', 'start'))

    assert_match(/\d{4}-\d{2}-\d{2}T/, parsed['ts'])
  end

  def test_json_includes_ctx_when_present
    Wurk::Context.with(jid: 'abc') do
      parsed = ::JSON.parse(format_with(Wurk::Logger::Formatters::JSON.new, 'INFO', 'x'))

      assert_equal({ 'jid' => 'abc' }, parsed['ctx'])
    end
  end

  def test_json_omits_ctx_when_empty
    parsed = ::JSON.parse(format_with(Wurk::Logger::Formatters::JSON.new, 'INFO', 'x'))

    refute parsed.key?('ctx')
  end

  # --- text that is not UTF-8 ------------------------------------------
  # An HTTP body or a driver's message is ASCII-8BIT. A formatter that raises on
  # it raises into the job that logged it, or loses the report of its failure.

  def test_a_binary_message_next_to_a_non_ascii_context_is_logged
    [Wurk::Logger::Formatters::Pretty, Wurk::Logger::Formatters::Plain,
     Wurk::Logger::Formatters::WithoutTimestamp].each do |formatter|
      line = Wurk::Context.with(tags: ['é']) { format_with(formatter.new, 'INFO', "body: \xE9".b) }

      assert_includes line.b, " tags=é: body: \xE9\n".b, formatter.name
    end
  end

  def test_a_binary_context_value_next_to_a_non_ascii_message_is_logged
    line = Wurk::Context.with(body: "\xE9".b) { format_with(Wurk::Logger::Formatters::Plain.new, 'INFO', 'é') }

    assert_includes line.b, " body=\xE9: é\n".b
  end

  def test_an_array_of_binary_and_other_text_is_logged
    line = Wurk::Context.with(tags: ['é', "\xE9".b, [1, ["\xE8".b]]]) do
      format_with(Wurk::Logger::Formatters::Plain.new, 'INFO', 'x')
    end

    assert_includes line.b, " tags=é,\xE9,1,\xE8: x\n".b
  end

  def test_an_object_whose_text_is_binary_is_logged
    line = Wurk::Context.with(error: RuntimeError.new("\xE9".b)) do
      format_with(Wurk::Logger::Formatters::Plain.new, 'INFO', 'é')
    end

    assert_includes line.b, " error=\xE9: é\n".b
  end

  def test_json_replaces_what_it_cannot_encode
    context = { 'body' => "\xE9".b, tags: ["caf\xE9"], job: { 'args' => [{ 'n' => Float::NAN }] }, ok: 1 }
    parsed = Wurk::Context.with(context) do
      ::JSON.parse(format_with(Wurk::Logger::Formatters::JSON.new, 'INFO', "é \xE9".b))
    end

    assert_equal "é \uFFFD", parsed['msg']
    assert_equal({ 'body' => "\uFFFD", 'tags' => ["caf\uFFFD"], 'job' => { 'args' => [{ 'n' => 'NaN' }] }, 'ok' => 1 },
                 parsed['ctx'])
  end
end

# Mutates process-global ENV via with_env, which is mutex-guarded so the class
# can still run under the parallel runner.
class LoggerEnvTest < Wurk::Test::UnitCase
  include LoggerTestHelpers

  parallelize_me!

  def teardown
    Thread.current[Wurk::Context::KEY] = nil
  end

  # --- formatter selection ---------------------------------------------

  def test_default_formatter_is_pretty_without_dyno_env
    with_env('DYNO' => nil) do
      logger = Wurk::Logger.new(IO::NULL)

      assert_kind_of Wurk::Logger::Formatters::Pretty, logger.formatter
    end
  end

  def test_default_formatter_is_without_timestamp_with_dyno_env
    with_env('DYNO' => 'web.1') do
      logger = Wurk::Logger.new(IO::NULL)

      assert_kind_of Wurk::Logger::Formatters::WithoutTimestamp, logger.formatter
    end
  end

  # --- end-to-end ------------------------------------------------------

  def test_logger_uses_pretty_formatter_in_practice
    io = StringIO.new
    logger = with_env('DYNO' => nil) { Wurk::Logger.new(io) }
    logger.info('booting')

    assert_match(/INFO/, io.string)
    assert_match(/booting/, io.string)
  end
end
