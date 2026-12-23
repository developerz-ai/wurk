# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/forked_probe'

# The probes of SidekiqRequireShimsTest are only worth something if each one starts clean.
class ForkedProbeTest < Wurk::Test::UnitCase
  def probe(...) = Wurk::Test::ForkedProbe.run(...)

  def test_a_script_gets_its_arguments_and_its_output_comes_back
    out, err, status = probe('print ARGV.join("-"); warn "note"', 'a', 'b')

    assert_equal 'a-b', out
    assert_equal "note\n", err
    assert_predicate status, :success?
  end

  # Bundler reads the gemspec, and with it Wurk::VERSION, in any process of this bundle.
  def test_what_one_script_loads_is_gone_for_the_next
    first, = probe('require "wurk"; $leak = 1; LEAK = 1; print defined?(Wurk::Client)')
    second, = probe('print [defined?(Wurk::Client), $leak, defined?(LEAK)].inspect')

    assert_equal ['constant', '[nil, nil, nil]'], [first, second]
  end

  def test_an_exception_and_an_exit_status_are_reported_as_ruby_would
    _out, err, status = probe('require "no/such/file"')

    refute_predicate status, :success?
    assert_match(%r{cannot load such file -- no/such/file \(LoadError\)}, err)
    refute_predicate probe('exit 3').last, :success?
  end

  def test_output_larger_than_a_pipe_does_not_block
    out, err, = probe('print "o" * 300_000; $stderr.print "e" * 300_000')

    assert_equal [300_000, 300_000], [out.size, err.size]
  end
end
