# frozen_string_literal: true

require 'json'
require 'open3'
require 'rbconfig'

module Wurk
  module Test
    # Runs scripts in processes where nothing but Bundler and json is loaded, the way
    # `ruby -rbundler/setup -rjson -Ilib -e SCRIPT ARGS` does, but boots Bundler once: a
    # small server process loads it, then forks one child per script. Half the CPU of a
    # one-line probe is that boot, and a test with ninety probes paid it ninety times.
    class ForkedProbe
      ROOT = File.expand_path('../..', __dir__)
      Status = Struct.new(:success) { alias_method :success?, :success }

      SERVER = <<~RUBY
        coverage = ARGV.shift
        %w[fast_rspec simplecov simplecov-cobertura].each { |name| require name } if coverage
        $stdout.sync = true
        while (line = $stdin.gets)
          request = JSON.parse(line)
          streams = { out: IO.pipe, err: IO.pipe }
          pid = fork do
            $stdin.reopen(File::NULL)
            $stdout.reopen(streams[:out].last)
            $stdout.sync = false
            $stderr.reopen(streams[:err].last)
            streams.each_value { |pipe| pipe.each(&:close) }
            require coverage if coverage
            ARGV.replace(request['args'])
            eval(request['script'], TOPLEVEL_BINDING, '-e', 1)
          end
          streams.each_value { |pipe| pipe.last.close }
          out, err = streams.values.map { |pipe| Thread.new { pipe.first.read } }.map(&:value)
          status = Process.wait2(pid).last
          puts JSON.generate('out' => out, 'err' => err, 'success' => status.success? == true)
        end
      RUBY

      # One per test process, started on first use; it ends when that process does.
      def self.run(script, *) = (@shared ||= new).run(script, *)

      def initialize
        env = { 'BUNDLE_GEMFILE' => File.join(ROOT, 'Gemfile') }
        coverage = ENV['COVERAGE'] ? [File.expand_path('subprocess_coverage.rb', __dir__)] : []
        @stdin, @stdout, = Open3.popen2(env, RbConfig.ruby, '-rbundler/setup', '-rjson', '-I', File.join(ROOT, 'lib'),
                                        '-e', SERVER, *coverage)
        @stdin.sync = true
      end

      # What Open3.capture3 returns: stdout, stderr and a status that knows #success?.
      def run(script, *args)
        @stdin.puts JSON.generate('script' => script, 'args' => args)
        reply = JSON.parse(@stdout.gets || raise('the probe server died; its stderr is above'))
        [reply['out'], reply['err'], Status.new(reply['success'])]
      end
    end
  end
end
