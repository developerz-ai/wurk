# frozen_string_literal: true

require 'wurk'

class OomInflightJob
  include Wurk::Job

  def perform
    path = ENV.fetch('OOM_PROOF_DIR')
    File.open("#{path}/started", 'a') { |file| file.puts(jid) }
    sleep 0.05 until File.exist?("#{path}/release")
    File.open("#{path}/completed", 'a') { |file| file.puts(jid) }
  end

  # Exercise the real ACK flush while the store is still offline. Ordinary
  # fetch can fail before it reaches the piggybacked ACK pipeline.
  module Acknowledgement
    def defer_ack(ack)
      super
      return if @oom_probe_attempted

      path = ENV.fetch('OOM_PROOF_DIR')
      return unless ack.jid == File.read("#{path}/private-jid").strip

      @oom_probe_attempted = true
      flush_pending_acks
    rescue RedisClient::ConnectionError
      raise unless held_acks.include?(ack)

      File.open("#{path}/offline-acks", 'a') { |file| file.puts(ack.jid) }
    end
  end
end

Wurk::Fetcher::Reliable.prepend(OomInflightJob::Acknowledgement)
