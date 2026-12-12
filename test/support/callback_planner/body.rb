# frozen_string_literal: true

class PlannerProofBody
  include Wurk::Job

  sidekiq_options retry: false
  def perform(sink)
    Wurk.redis { |conn| conn.call('INCR', sink) }
  end
end
