# frozen_string_literal: true

module ProofCallbackScripts
  POINTS = {
    'after_commit' => 'callback-admission-committed:', 'after_member' => 'callback-member-installed:',
    'after_push' => 'callback-queue-published:', 'after_published' => 'callback-publication-recorded:'
  }.freeze

  def self.publish(client, parent, job, point)
    source = Wurk::Lua::SCRIPTS.fetch(:callback_publish)
    marker = "-- #{POINTS.fetch(point)}"
    raise 'missing controlled publication boundary' unless source.include?(marker)

    cause = point == 'after_commit' ? 'accounting commit' : point
    injection = "error('injected after callback #{cause}')\n-- #{POINTS.fetch(point)}"
    source = source.sub(marker, injection)
    client.call('EVAL', source, 4, "b-#{parent}", "b-#{parent}-jids", "queue:#{job.fetch('queue')}", 'queues',
                job.fetch('jid'), job.fetch('queue'), JSON.generate(job), Wurk::Batch::DEFAULT_EXPIRY_SECONDS)
  end
end
