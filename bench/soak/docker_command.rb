# frozen_string_literal: true

require 'open3'

module WurkSoak
  class DockerCommand
    TIMEOUT = 30
    MAX_OUTPUT = 1024 * 1024

    def initialize(host: nil)
      @environment = host ? { 'DOCKER_HOST' => nil, 'DOCKER_CONTEXT' => nil } : {}
      @endpoint = host ? ['--host', host] : []
    end

    def call(*arguments)
      output, error, status = capture(arguments)
      raise "owned Docker operation failed: #{arguments.first}: #{error}" unless status.success?

      arguments.first == 'logs' ? output + error : output
    end

    private

    def capture(arguments)
      Open3.popen3(@environment, 'docker', *@endpoint, *arguments) do |input, output, error, waiter|
        input.close
        readers = [output, error].map { |pipe| Thread.new { pipe.read(MAX_OUTPUT + 1) || '' } }
        raise "owned Docker operation timed out: #{arguments.first}" unless waiter.join(TIMEOUT)

        results = readers.map(&:value)
        raise 'owned Docker output exceeded its budget' if results.any? { |text| text.bytesize > MAX_OUTPUT }

        [*results, waiter.value]
      ensure
        terminate(waiter)
        readers&.each(&:join)
      end
    end

    def terminate(waiter)
      return unless waiter&.alive?

      Process.kill(:KILL, waiter.pid)
      waiter.join
    rescue Errno::ESRCH
      waiter.join
    end
  end
end
