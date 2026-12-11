# frozen_string_literal: true

class PlannerProofCallback
  def on_complete(_status, options)
    Wurk.redis { |conn| conn.call('INCR', "#{options.fetch('sink')}:complete") }
  end

  def on_success(_status, options)
    Wurk.redis { |conn| conn.call('INCR', "#{options.fetch('sink')}:success") }
  end
end
