# frozen_string_literal: true

class EnrollmentProofCallback
  def on_success(_status, options)
    Wurk.redis { |conn| conn.call('INCR', options.fetch('sink')) }
  end
end
