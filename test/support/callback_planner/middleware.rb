# frozen_string_literal: true

class PlannerProofMiddleware
  def call(_worker, job, _queue, pool)
    if job['class'] == 'Wurk::Batch::CallbackJob'
      key = job.fetch('args').fetch(3).fetch('probe')
      pool.with { |conn| conn.call('INCR', key) }
      job['prepared_by'] = ENV.fetch('PROBE_VERSION', 'initial')
    end
    yield
  end
end
