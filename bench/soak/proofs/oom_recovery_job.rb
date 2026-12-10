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
end
