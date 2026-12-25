# frozen_string_literal: true

require_relative '../test_helper'
require 'rbconfig'

# A runner killed with SIGKILL runs no teardown, so what it started has to end by itself.
class OrphanReaperTest < Wurk::Test::UnitCase
  SUPPORT = File.expand_path('../support/orphan_reaper', __dir__)
  LIB = File.expand_path('../../lib', __dir__)

  # A spawned group with a grandchild, and a fork: the shapes the suite starts swarms in.
  RUNNER = <<~RUBY
    spawned = Process.spawn('sh', '-c', 'sleep 60 & echo $!; wait', pgroup: true, out: $stdout)
    forked = fork { sleep 60 }
    puts spawned, forked
    $stdout.flush
    sleep 60
  RUBY

  def test_nothing_survives_a_runner_killed_with_sigkill
    reader, writer = IO.pipe
    # With wurk loaded first, as the suite has it: `Process` inside `module Wurk` is Wurk::Process.
    runner = ::Process.spawn(RbConfig.ruby, '-I', LIB, '-r', 'wurk', '-r', SUPPORT, '-e', RUNNER, out: writer)
    writer.close
    pids = Array.new(3) { Integer(reader.gets) }

    assert(pids.all? { |pid| running?(pid) }, 'the runner started nothing')
    ::Process.kill('KILL', runner)
    ::Process.wait(runner)

    deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + 10
    sleep 0.05 while pids.any? { |pid| running?(pid) } && ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) < deadline

    assert_empty(pids.select { |pid| running?(pid) })
  ensure
    reader&.close
  end

  private

  # A zombie has ended; only its new parent has yet to collect it.
  def running?(pid)
    ::Process.kill(0, pid)
    !File.exist?("/proc/#{pid}/stat") || File.read("/proc/#{pid}/stat").rpartition(') ').last[0] != 'Z'
  rescue Errno::ESRCH, Errno::ENOENT
    false
  end
end
